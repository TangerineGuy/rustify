use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::mpsc::{Receiver, Sender};

use rust_glass::prelude::*;

const SIDE: u32 = 192;
const UPLOADS_PER_FRAME: usize = 4;

enum LoadResult {
    Ok(Decoded),
    Failed(String),
}

struct Decoded {
    url: String,
    rgba: Vec<u8>,
    raw: Vec<u8>,
}

pub(crate) struct ArtCache {
    entries: HashMap<String, ImageId>,
    pending: HashSet<String>,
    bytes: HashMap<String, Vec<u8>>,
    tx: Sender<LoadResult>,
    rx: Receiver<LoadResult>,
}

impl ArtCache {
    pub fn new() -> Self {
        let (tx, rx) = std::sync::mpsc::channel();
        Self {
            entries: HashMap::new(),
            pending: HashSet::new(),
            bytes: HashMap::new(),
            tx,
            rx,
        }
    }

    pub fn get(&self, url: &str) -> Option<ImageId> {
        self.entries.get(url).copied()
    }

    pub fn insert_direct(&mut self, url: String, id: ImageId, bytes: Vec<u8>) {
        self.entries.insert(url.clone(), id);
        self.bytes.insert(url, bytes);
    }

    pub fn get_bytes(&self, url: &str) -> Option<&Vec<u8>> {
        self.bytes.get(url)
    }

    pub fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Drop all ImageId mappings without calling ctx.remove_image().
    /// Used when the renderer has been destroyed and old IDs are invalid.
    pub fn clear_stale_ids(&mut self) {
        self.entries.clear();
    }

    pub fn request(&mut self, urls: Vec<String>, cache_dir: Option<PathBuf>) {
        let total = urls.len();
        let needed: Vec<String> = urls
            .into_iter()
            .filter(|url| !self.entries.contains_key(url) && !self.pending.contains(url))
            .collect();
        if needed.is_empty() {
            return;
        }
        for url in &needed {
            self.pending.insert(url.clone());
        }
        let chunks: Vec<Vec<String>> = {
            let n = needed.len();
            let t = 2.min(n);
            let chunk_size = (n + t - 1) / t;
            needed.chunks(chunk_size).map(|c| c.to_vec()).collect()
        };
        let tx_net = self.tx.clone();
        let cache_dir_net = cache_dir.clone();
        let (net_tx, net_rx) = std::sync::mpsc::channel::<String>();
        for chunk in chunks {
            let tx = self.tx.clone();
            let cache_dir = cache_dir.clone();
            let net_tx = net_tx.clone();
            std::thread::spawn(move || {
                for url in chunk {
                    let cache_file =
                        cache_dir.as_ref().map(|d| d.join(super::img_cache_key(&url)));
                    if let Some(raw) = cache_file.as_ref().and_then(|f| std::fs::read(f).ok()) {
                        if let Ok(img) = image::load_from_memory(&raw) {
                            let rgba = img.resize_to_fill(SIDE, SIDE, image::imageops::FilterType::Triangle).into_rgba8().into_raw();
                            let _ = tx.send(LoadResult::Ok(Decoded { url, rgba, raw }));
                        } else {
                            let _ = tx.send(LoadResult::Failed(url));
                        }
                    } else {
                        let _ = net_tx.send(url);
                    }
                }
            });
        }
        drop(net_tx);
        std::thread::spawn(move || {
            let need_network: Vec<String> = net_rx.iter().collect();
            if need_network.is_empty() {
                return;
            }
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async {
                let semaphore = std::sync::Arc::new(tokio::sync::Semaphore::new(4));
                let mut tasks = Vec::with_capacity(need_network.len());
                for url in need_network {
                    let tx = tx_net.clone();
                    let cache_dir = cache_dir_net.clone();
                    let sem = semaphore.clone();
                    tasks.push(tokio::spawn(async move {
                        let _permit = sem.acquire().await;
                        let cache_file =
                            cache_dir.as_ref().map(|d| d.join(super::img_cache_key(&url)));
                        let downloaded = match reqwest::get(&url).await {
                            Ok(resp) => resp.bytes().await,
                            Err(e) => Err(e),
                        };
                        match downloaded {
                            Ok(resp_bytes) => {
                                let raw = resp_bytes.to_vec();
                                if let Some(f) = &cache_file {
                                    let _ = std::fs::write(f, &raw);
                                }
                                if let Ok(img) = image::load_from_memory(&raw) {
                                    let rgba = img.resize_to_fill(SIDE, SIDE, image::imageops::FilterType::Triangle).into_rgba8().into_raw();
                                    let _ = tx.send(LoadResult::Ok(Decoded { url, rgba, raw }));
                                } else {
                                    let _ = tx.send(LoadResult::Failed(url));
                                }
                            }
                            Err(_) => {
                                let _ = tx.send(LoadResult::Failed(url));
                            }
                        }
                    }));
                }
                for task in tasks {
                    let _ = task.await;
                }
            });
        });
    }

    pub fn poll(&mut self, ctx: &mut Context) -> bool {
        let mut got = false;
        let mut uploaded = 0usize;
        let mut more = false;
        loop {
            if uploaded >= UPLOADS_PER_FRAME {
                more = true;
                break;
            }
            match self.rx.try_recv() {
                Ok(LoadResult::Ok(d)) => {
                    self.pending.remove(&d.url);
                    let id = ctx.add_image(SIDE, SIDE, d.rgba);
                    self.entries.insert(d.url.clone(), id);
                    self.bytes.insert(d.url, d.raw);
                    got = true;
                    uploaded += 1;
                }
                Ok(LoadResult::Failed(url)) => {
                    self.pending.remove(&url);
                }
                Err(_) => break,
            }
        }
        if got {
            ctx.request_relayout();
        }
        if more {
            ctx.request_repaint();
        }
        got
    }

    /// Re-upload all cached images to the GPU asynchronously from in-memory bytes.
    /// Used after Android suspend/resume so the UI renders immediately instead of
    /// freezing on a black screen while decoding every JPEG on the main thread.
    pub fn reupload(&mut self, ctx: &mut Context) {
        if self.bytes.is_empty() {
            return;
        }
        for (_, id) in self.entries.drain() {
            ctx.remove_image(id);
        }
        let items: Vec<(String, Vec<u8>)> = self
            .bytes
            .iter()
            .filter(|(url, _)| !self.pending.contains(*url))
            .map(|(url, raw)| (url.clone(), raw.clone()))
            .collect();
        if items.is_empty() {
            return;
        }
        for (url, _) in &items {
            self.pending.insert(url.clone());
        }
        let tx = self.tx.clone();
        std::thread::spawn(move || {
            for (url, raw) in items {
                if let Ok(img) = image::load_from_memory(&raw) {
                    let rgba = img
                        .resize_to_fill(SIDE, SIDE, image::imageops::FilterType::Triangle)
                        .into_rgba8()
                        .into_raw();
                    let _ = tx.send(LoadResult::Ok(Decoded { url, rgba, raw }));
                } else {
                    let _ = tx.send(LoadResult::Failed(url));
                }
            }
        });
    }

    pub fn clear(&mut self, ctx: &mut Context) {
        for id in self.entries.values() {
            ctx.remove_image(*id);
        }
        self.entries.clear();
        self.pending.clear();
        self.bytes.clear();
        let (tx, rx) = std::sync::mpsc::channel();
        self.tx = tx;
        self.rx = rx;
    }

    pub fn request_all_visible(&mut self, rustify: &VisibleData, cache_dir: Option<PathBuf>) {
        let mut urls = Vec::new();
        if let Some(data) = &rustify.home {
            for section in &data.sections {
                for card in &section.cards {
                    if let Some(url) = card.art.pick(640) {
                        urls.push(url);
                    }
                }
            }
        }
        if let Some(top) = &rustify.search_results.top {
            if let Some(url) = &top.art_url {
                urls.push(url.clone());
            }
        }
        for t in &rustify.search_results.tracks {
            if let Some(url) = &t.art_url {
                urls.push(url.clone());
            }
        }
        for card in rustify.search_results.albums.iter()
            .chain(rustify.search_results.artists.iter())
            .chain(rustify.search_results.playlists.iter())
        {
            if let Some(url) = &card.art_url {
                urls.push(url.clone());
            }
        }
        if let Some(lib) = &rustify.library {
            for item in &lib.items {
                if let Some(url) = item.art.pick(640) {
                    urls.push(url);
                }
            }
        }
        if let Some(cards) = &rustify.browse {
            for card in cards.iter() {
                if let Some(url) = card.art.pick(640) {
                    urls.push(url);
                }
            }
        }
        if let Some(recents) = &rustify.recents {
            for item in &recents.items {
                if let Some(url) = item.art.pick(640) {
                    urls.push(url);
                }
            }
        }
        if !urls.is_empty() {
            self.request(urls, cache_dir);
        }
    }
}

pub(crate) struct VisibleData<'a> {
    pub home: Option<&'a rustify_core::catalog::HomeData>,
    pub search_results: &'a crate::streaming::OnlineSearchResults,
    pub library: Option<&'a rustify_core::catalog::LibraryV3>,
    pub browse: Option<&'a Vec<rustify_core::catalog::BrowseCard>>,
    pub recents: Option<&'a rustify_core::catalog::RecentsPage>,
}
