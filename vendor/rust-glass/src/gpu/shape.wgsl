// Everything that is not glass: fills, strokes, shadows, text, icons, images.

struct Shape {
    rect: vec4f,
    uv: vec4f,          // texture coords, or gradient direction in xy
    color: vec4f,
    color2: vec4f,
    radius: vec2f,
    stroke: f32,
    soft: f32,
    clip: vec4f,
    kind: u32,
    mask: u32,
    power: f32,
    pad: f32,
};

@group(0) @binding(3) var<storage, read> shapes: array<Shape>;
@group(1) @binding(0) var glyphs: texture_2d<f32>;
@group(1) @binding(1) var sprites: texture_2d<f32>;
@group(2) @binding(0) var image: texture_2d<f32>;

const RRECT: u32 = 0u;
const GLYPH: u32 = 1u;
const SPRITE: u32 = 2u;
const IMAGE: u32 = 3u;
const ARC: u32 = 4u;
const LINE: u32 = 5u;
// The inside of glass drawn at half resolution: premultiplied, scaled up.
const HALF: u32 = 6u;
const NV12: u32 = 7u;
const WAVES: u32 = 8u;

// Same palette and resting curves as the software wallpaper. Only the
// wave geometry and the position of the highlights change over time.
fn waves(uv: vec2f, dark: f32, m: vec4f, pixel: vec2f) -> vec3f {
    let a = mix(vec3f(228,246,255), vec3f(11,22,51), dark);
    let b = mix(vec3f(202,192,255), vec3f(33,24,88), dark);
    let c = mix(vec3f(100,155,255), vec3f(24,77,157), dark);
    let d = mix(vec3f(236,255,255), vec3f(113,217,255), dark);
    let e = mix(vec3f(131,117,248), vec3f(117,93,250), dark);
    let f = mix(vec3f(190,234,255), vec3f(8,15,40), dark);
    let x = uv.x - 0.5;
    let t = vec4f(0,1,2,3);
    let glow = (uv - vec2f(0.12 + 0.065*m.y, 0.52 + 0.045*m.w)) * vec2f(3., 2.44949);
    var col = mix(mix(a, b, dot(uv,vec2f(0.68,0.32))), c, exp(-dot(glow,glow))*0.9);
    let bend = sin(x*4.6 + t*1.6 + m*0.25);
    let v = uv.y - (0.34 + 0.15*t + bend*(0.13 + 0.012*m.wxyz)
        - x*(0.16 + t*0.04) + 0.013*m.zwxy);
    let light = 0.5 + 0.5*cos(x*6.0 + t*2.0 + m.yzwx*0.56);
    let shine = light*light;
    let edge = array<vec3f,4>(d,d,e,d);
    let base = array<vec3f,4>(c,e,f,c);
    let rim = exp(-abs(v)*45.) * (0.08 + 0.32*shine);
    let silk = exp(-max(v,vec4f(0.))*9.) * (0.12 + 0.5*shine);
    let cover = clamp(v*G.size.y + 0.5, vec4f(0.), vec4f(1.)) * (0.26 + 0.15*t);
    for (var i = 0; i < 4; i++) {
        col = mix(col, mix(base[i], edge[i], silk[i]), cover[i]);
        col = mix(col, edge[i], rim[i]);
    }
    // Screen-space dither keeps long gradients smooth without temporal noise.
    let noise = fract(52.982 * fract(dot(pixel, vec2f(0.06711056, 0.00583715)))) - 0.5;
    return (col + noise) / 255.;
}

struct VOut {
    @builtin(position) pos: vec4f,
    @location(0) p: vec2f,
    @location(1) t: vec2f,
    @location(2) @interpolate(flat) rect: vec4f,
    @location(3) @interpolate(flat) color: vec4f,
    @location(4) @interpolate(flat) color2: vec4f,
    @location(5) @interpolate(flat) clip: vec4f,
    @location(6) @interpolate(flat) params: vec4f,   // radius.x, radius.y, stroke, soft
    @location(7) @interpolate(flat) meta: vec4u,     // kind, mask, bitcast(power), shape index
    @location(8) @interpolate(flat) uv_xy: vec2f,
};

@vertex
fn vs(@builtin(vertex_index) vi: u32, @builtin(instance_index) ii: u32) -> VOut {
    let s = shapes[ii];
    let c = quad_corner(vi);
    var lo = s.rect.xy;
    var hi = s.rect.zw;
    if (s.kind == LINE) {
        let r = s.stroke + 1.0;
        lo = min(s.rect.xy, s.rect.zw) - r;
        hi = max(s.rect.xy, s.rect.zw) + r;
    } else if (s.kind == RRECT || s.kind == ARC) {
        let e = s.soft * 2.5 + 1.0;
        lo -= e;
        hi += e;
    }
    var o: VOut;
    o.p = mix(lo, hi, c);
    o.t = mix(s.uv.xy, s.uv.zw, c);
    o.pos = to_ndc(o.p);
    o.rect = s.rect;
    o.color = s.color;
    o.color2 = s.color2;
    o.clip = s.clip;
    o.params = vec4f(s.radius.x, s.radius.y, s.stroke, s.soft);
    o.meta = vec4u(s.kind, s.mask, bitcast<u32>(s.power), ii);
    o.uv_xy = s.uv.xy;
    if (s.kind == IMAGE) {
        let sz = max(s.rect.zw - s.rect.xy, vec2f(1.0));
        let texels = abs(s.uv.zw - s.uv.xy) * vec2f(textureDimensions(image));
        let ratio = texels / sz;
        o.uv_xy.x = max(log2(max(max(ratio.x, ratio.y), 0.001)), 0.0);
    }
    return o;
}

@fragment
fn fs(in: VOut) -> @location(0) vec4f {
    let p = in.p;
    let kind = in.meta.x;
    let mask = in.meta.y;
    let power = bitcast<f32>(in.meta.z);
    let radius = in.params.xy;
    let stroke = in.params.z;
    let soft = in.params.w;
    let s_rect = in.rect;
    let clip = in.clip;
    var cov = 1.0;
    var color = in.color;

    if (kind == GLYPH) {
        cov = textureSampleLevel(glyphs, samp, in.t, 0.0).r;
        if (radius.y > 0.0) {
            let edge = radius.x;
            let amount = smoothstep(edge - radius.y, edge + radius.y, p.x);
            color = mix(in.color2, color, amount);
        }
        let a = color.a * cov * clip_coverage(clip, p) * mask_coverage(mask, p);
        return vec4f(color.rgb * a, a);
    }

    if (kind == SPRITE) {
        let t = textureSampleLevel(sprites, samp, in.t, 0.0);
        color = vec4f(t.rgb / max(t.a, 1e-4), t.a * color.a);
        let a = color.a * clip_coverage(clip, p) * mask_coverage(mask, p);
        return vec4f(color.rgb * a, a);
    }

    let center = (s_rect.xy + s_rect.zw) * 0.5;
    let half = (s_rect.zw - s_rect.xy) * 0.5;

    if (kind == WAVES) {
        let rgb = waves(in.t, color.r, in.color2, p);
        return vec4f(rgb, 1.) * color.a * clip_coverage(clip, p) * mask_coverage(mask, p);
    }
    if (kind == NV12) {
        // The aligned Y plane is followed by interleaved CbCr at half resolution.
        // Clamp to visible texel centres so the driver padding cannot bleed in.
        let s_uv = shapes[in.meta.w].uv;
        let dims = textureDimensions(image);
        let xy = clamp(in.t, vec2f(0.5), s_uv.zw - 0.5);
        // Full-range BT.709, matching the native video processor.
        let y = textureSampleLevel(image, samp, xy / vec2f(dims), 0.0).r;
        let uv = vec2i(i32(xy.x * 0.5)*2, i32(dims.y / 3u * 2u) + i32(xy.y * 0.5));
        let u = textureLoad(image, uv, 0).r - 128.0/255.0;
        let v = textureLoad(image, uv + vec2i(1,0), 0).r - 128.0/255.0;
        let rgb = clamp(vec3f(y + 1.5748*v, y - 0.187324*u - 0.468124*v, y + 1.8556*u), vec3f(0.), vec3f(1.));
        return vec4f(rgb, 1.) * color.a * clip_coverage(clip, p) * mask_coverage(mask, p);
    }
    if (kind == HALF) {
        let t = textureSampleLevel(image, samp, in.t, 0.0);
        return t * clip_coverage(clip, p) * mask_coverage(mask, p);
    }
    if (kind == LINE) {
        let a = s_rect.xy;
        let ab = s_rect.zw - a;
        let h = clamp(dot(p - a, ab) / max(dot(ab, ab), 1e-5), 0.0, 1.0);
        let d = length(p - a - ab * h) - stroke;
        cov = edge_aa(d);
    } else if (kind == ARC) {
        // radius.x = start angle, radius.y = sweep, round caps
        let q = p - center;
        let rr = min(half.x, half.y) - stroke;
        var ang = atan2(q.y, q.x) - radius.x;
        ang = ang - floor(ang / 6.2831853) * 6.2831853;
        var d: f32;
        if (ang <= radius.y) {
            d = abs(length(q) - rr) - stroke;
        } else {
            let e0 = vec2f(cos(radius.x), sin(radius.x)) * rr;
            let e = radius.x + radius.y;
            let e1 = vec2f(cos(e), sin(e)) * rr;
            d = min(length(q - e0), length(q - e1)) - stroke;
        }
        cov = edge_aa(d);
        // The round cap before the start keeps the start color.
        var at = clamp(ang / max(radius.y, 1e-3), 0.0, 1.0);
        if (ang > radius.y && 6.2831853 - ang < ang - radius.y) {
            at = 0.0;
        }
        color = mix(color, in.color2, at);
    } else {
        let d = sd_squircle(p - center, half, radius, power).x;
        if (stroke > 0.0) {
            cov = edge_aa(abs(d + stroke * 0.5) - stroke * 0.5);
        } else if (soft > 0.0) {
            cov = 1.0 / (1.0 + exp(d / (soft * 0.42)));
        } else {
            cov = edge_aa(d);
        }
        if (kind == IMAGE) {
            let t = textureSampleLevel(image, samp, in.t, in.uv_xy.x);
            color = vec4f(t.rgb * color.rgb, t.a * color.a);
        } else {
            let t = clamp(dot((p - s_rect.xy) / max(half * 2.0, vec2f(1.0)), in.uv_xy), 0.0, 1.0);
            color = mix(color, in.color2, t);
        }
    }

    let a = color.a * cov * clip_coverage(clip, p) * mask_coverage(mask, p);
    return vec4f(color.rgb * a, a);
}
