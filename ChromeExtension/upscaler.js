// Upscaling and sharpening follow AMD FidelityFX Super Resolution 1 (EASU and RCAS), written here for WebGPU.
//
// Copyright (c) 2021 Advanced Micro Devices, Inc. All rights reserved.
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files(the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and / or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions :
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.

const FULL = /* wgsl */ `
@vertex fn full(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  return vec4f(vec2f(f32((i << 1u) & 2u), f32(i & 2u)) * 2.0 - 1.0, 0.0, 1.0);
}
`;

// The game's frame as it was decoded, turned into plain colors and into brightness for finding the motion.
const READ = /* wgsl */ `${FULL}
@group(0) @binding(0) var video: texture_external;
struct Out { @location(0) color: vec4f, @location(1) light: vec4f }
@fragment fn main(@builtin(position) at: vec4f) -> Out {
  let c = textureLoad(video, vec2i(at.xy)).rgb;
  return Out(vec4f(c, 1.0), vec4f(dot(c, vec3f(0.25, 0.5, 0.25))));
}
`;

const ENLARGE = /* wgsl */ `${FULL}
@group(0) @binding(0) var game: texture_2d<f32>;
@group(0) @binding(1) var edge: sampler;
@group(0) @binding(2) var<uniform> size: vec2f;

struct Slope { dir: vec2f, len: f32 }

fn slope(s: Slope, w: f32, a: f32, b: f32, c: f32, d: f32, e: f32) -> Slope {
  let dir = vec2f(d - b, e - a);
  let most = vec2f(max(abs(d - c), abs(c - b)), max(abs(e - c), abs(c - a)));
  let len = saturate(abs(dir) / max(most, vec2f(1e-5)));
  return Slope(s.dir + dir * w, s.len + dot(len * len, vec2f(w)));
}

// Color in rgb, weight in a.
fn tap(off: vec2f, dir: vec2f, len: vec2f, lob: f32, clp: f32, c: vec3f) -> vec4f {
  let v = vec2f(dot(off, dir), dot(off, vec2f(-dir.y, dir.x))) * len;
  let d2 = min(dot(v, v), clp);
  var b = 0.4 * d2 - 1.0;
  var a = lob * d2 - 1.0;
  b *= b;
  a *= a;
  b = 25.0 / 16.0 * b - (25.0 / 16.0 - 1.0);
  return vec4f(c, 1.0) * (b * a);
}

@fragment fn main(@builtin(position) at: vec4f) -> @location(0) vec4f {
  let input = vec2f(textureDimensions(game));
  let one = 1.0 / input;
  var pp = at.xy * input / size - 0.5;
  let fp = floor(pp);
  pp -= fp;
  //    b c
  //  e f g h
  //  i j k l
  //    n o
  let p0 = (fp + vec2f(1.0, -1.0)) * one;
  let p1 = p0 + vec2f(-1.0, 2.0) * one;
  let p2 = p0 + vec2f(1.0, 2.0) * one;
  let p3 = p0 + vec2f(0.0, 4.0) * one;
  let bczzR = textureGather(0, game, edge, p0);
  let bczzG = textureGather(1, game, edge, p0);
  let bczzB = textureGather(2, game, edge, p0);
  let ijfeR = textureGather(0, game, edge, p1);
  let ijfeG = textureGather(1, game, edge, p1);
  let ijfeB = textureGather(2, game, edge, p1);
  let klhgR = textureGather(0, game, edge, p2);
  let klhgG = textureGather(1, game, edge, p2);
  let klhgB = textureGather(2, game, edge, p2);
  let zzonR = textureGather(0, game, edge, p3);
  let zzonG = textureGather(1, game, edge, p3);
  let zzonB = textureGather(2, game, edge, p3);

  let bczz = bczzB * 0.5 + (bczzR * 0.5 + bczzG);
  let ijfe = ijfeB * 0.5 + (ijfeR * 0.5 + ijfeG);
  let klhg = klhgB * 0.5 + (klhgR * 0.5 + klhgG);
  let zzon = zzonB * 0.5 + (zzonR * 0.5 + zzonG);
  let b = bczz.x; let c = bczz.y;
  let i = ijfe.x; let j = ijfe.y; let f = ijfe.z; let e = ijfe.w;
  let k = klhg.x; let l = klhg.y; let h = klhg.z; let g = klhg.w;
  let o = zzon.z; let n = zzon.w;

  var s = Slope(vec2f(0.0), 0.0);
  s = slope(s, (1.0 - pp.x) * (1.0 - pp.y), b, e, f, g, j);
  s = slope(s, pp.x * (1.0 - pp.y), c, f, g, h, k);
  s = slope(s, (1.0 - pp.x) * pp.y, f, i, j, k, n);
  s = slope(s, pp.x * pp.y, g, j, k, l, o);

  let r = dot(s.dir, s.dir);
  let flat = r < 1.0 / 32768.0;
  let dir = select(s.dir * inverseSqrt(max(r, 1.0 / 32768.0)), vec2f(1.0, s.dir.y), flat);
  var len = s.len * 0.5;
  len *= len;
  let stretch = dot(dir, dir) / max(abs(dir.x), abs(dir.y));
  let len2 = vec2f(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
  let lob = 0.5 + ((1.0 / 4.0 - 0.04) - 0.5) * len;
  let clp = 1.0 / lob;

  let F = vec3f(ijfeR.z, ijfeG.z, ijfeB.z);
  let G = vec3f(klhgR.w, klhgG.w, klhgB.w);
  let J = vec3f(ijfeR.y, ijfeG.y, ijfeB.y);
  let K = vec3f(klhgR.x, klhgG.x, klhgB.x);
  var a = tap(vec2f(0.0, -1.0) - pp, dir, len2, lob, clp, vec3f(bczzR.x, bczzG.x, bczzB.x));
  a += tap(vec2f(1.0, -1.0) - pp, dir, len2, lob, clp, vec3f(bczzR.y, bczzG.y, bczzB.y));
  a += tap(vec2f(-1.0, 1.0) - pp, dir, len2, lob, clp, vec3f(ijfeR.x, ijfeG.x, ijfeB.x));
  a += tap(vec2f(0.0, 1.0) - pp, dir, len2, lob, clp, J);
  a += tap(vec2f(0.0, 0.0) - pp, dir, len2, lob, clp, F);
  a += tap(vec2f(-1.0, 0.0) - pp, dir, len2, lob, clp, vec3f(ijfeR.w, ijfeG.w, ijfeB.w));
  a += tap(vec2f(1.0, 1.0) - pp, dir, len2, lob, clp, K);
  a += tap(vec2f(2.0, 1.0) - pp, dir, len2, lob, clp, vec3f(klhgR.y, klhgG.y, klhgB.y));
  a += tap(vec2f(2.0, 0.0) - pp, dir, len2, lob, clp, vec3f(klhgR.z, klhgG.z, klhgB.z));
  a += tap(vec2f(1.0, 0.0) - pp, dir, len2, lob, clp, G);
  a += tap(vec2f(1.0, 2.0) - pp, dir, len2, lob, clp, vec3f(zzonR.z, zzonG.z, zzonB.z));
  a += tap(vec2f(0.0, 2.0) - pp, dir, len2, lob, clp, vec3f(zzonR.w, zzonG.w, zzonB.w));
  let low = min(min(F, G), min(J, K));
  let high = max(max(F, G), max(J, K));
  return vec4f(clamp(a.rgb / a.a, low, high), 1.0);
}
`;

const HALVE = /* wgsl */ `${FULL}
@group(0) @binding(0) var light: texture_2d<f32>;
@fragment fn main(@builtin(position) at: vec4f) -> @location(0) vec4f {
  let p = vec2i(at.xy) * 2;
  let most = vec2i(textureDimensions(light)) - 1;
  return (textureLoad(light, min(p, most), 0) + textureLoad(light, min(p + vec2i(1, 0), most), 0)
    + textureLoad(light, min(p + vec2i(0, 1), most), 0) + textureLoad(light, min(p + vec2i(1, 1), most), 0)) * 0.25;
}
`;

// Motion is how far the picture moved since the frame before, one direction for every CELL x CELL pixels of a level,
// found by comparing 8 x 8 pixels, four at a time. xy is the motion in the level's pixels, z how badly it matches
// and w whether it could as well stand still: 1 if so, 2 if it cannot have moved with the camera.
const COMPARE = /* wgsl */ `
@group(0) @binding(0) var now: texture_2d<f32>;
@group(0) @binding(1) var before: texture_2d<f32>;
@group(0) @binding(2) var edge: sampler;
override CELL: i32 = 2;
var<private> block: array<vec4f, 16>;
var<private> corner: vec2i;

fn take(cell: vec2i) {
  corner = cell * CELL + CELL / 2 - 4;
  let one = 1.0 / vec2f(textureDimensions(now));
  for (var i = 0; i < 16; i++) { block[i] = textureGather(0, now, edge, vec2f(corner + 2 * vec2i(i % 4, i / 4) + 1) * one); }
}
fn differ(m: vec2i, limit: f32) -> f32 {
  let size = vec2i(textureDimensions(before));
  let one = 1.0 / vec2f(size);
  var sum = 0.0;
  for (var i = 0; i < 16; i++) {
    let p = corner + 2 * vec2i(i % 4, i / 4) - m;
    // What just came into the picture has nothing to compare with.
    if (any(p < vec2i(0)) || any(p + 1 >= size)) { sum += 0.2; }
    else { sum += dot(abs(block[i] - textureGather(0, before, edge, vec2f(p + 1) * one)), vec4f(1.0)); }
    if (i % 4 == 3 && sum > limit * 64.0) { break; }
  }
  return sum / 64.0;
}
`;

// The smallest level, 1/16 of the size: every motion up to 224 pixels across and 128 down.
const SEARCH = /* wgsl */ `${COMPARE}
@group(0) @binding(3) var found: texture_storage_2d<rgba16float, write>;
@compute @workgroup_size(4, 4) fn main(@builtin(global_invocation_id) id: vec3u) {
  if (any(id.xy >= textureDimensions(found))) { return; }
  take(vec2i(id.xy));
  var best = vec2i(0);
  var least = differ(best, 9.0);
  for (var y = -8; y <= 8; y++) {
    for (var x = -14; x <= 14; x++) {
      let m = vec2i(x, y);
      let extra = 0.0003 * length(vec2f(m));
      let d = differ(m, least - extra) + extra;
      if (d < least) { least = d; best = m; }
    }
  }
  textureStore(found, id.xy, vec4f(vec2f(best), least, 0.0));
}
`;

// Each larger level starts from what the one before it found nearby.
const REFINE = /* wgsl */ `${FULL}${COMPARE}
@group(0) @binding(3) var coarse: texture_2d<f32>;
@group(0) @binding(4) var camera: texture_2d<f32>;
override SCALE: f32 = 8.0;
override LAST: bool = false;

fn extra(m: vec2i, around: vec2f) -> f32 { return 0.0008 * min(distance(vec2f(m), around), 8.0); }

@fragment fn main(@builtin(position) at: vec4f) -> @location(0) vec4f {
  let cell = vec2i(at.xy);
  take(cell);
  let most = vec2i(textureDimensions(coarse)) - 1;
  let over = cell * CELL / 4;
  let around = textureLoad(coarse, min(over, most), 0).xy * 2.0;
  let parent = vec2i(around);
  var best = parent;
  var least = differ(best, 9.0);
  for (var i = 0; i < 11; i++) {
    var m = vec2i(0);
    if (i == 10) { m = vec2i(round(textureLoad(camera, vec2i(0), 0).xy / SCALE)); }
    if (i < 9) { m = vec2i(textureLoad(coarse, clamp(over + vec2i(i % 3 - 1, i / 3 - 1), vec2i(0), most), 0).xy * 2.0); }
    if (all(m == parent) || all(m == best)) { continue; }
    let e = extra(m, around);
    let d = differ(m, least - e) + e;
    if (d < least) { least = d; best = m; }
  }
  let start = best;
  for (var i = 0; i < 9; i++) {
    if (i == 4) { continue; }
    let m = start + vec2i(i % 3 - 1, i / 3 - 1);
    let e = extra(m, around);
    let d = differ(m, least - e) + e;
    if (d < least) { least = d; best = m; }
  }
  var m = vec2f(best);
  var still = 0.0;
  if (LAST) {
    let standing = differ(vec2i(0), 9.0);
    if (standing < 0.015) {
      let turned = differ(vec2i(round(textureLoad(camera, vec2i(0), 0).xy / SCALE)), 9.0);
      still = select(1.0, 2.0, turned > standing + 0.008);
      if (still == 2.0 && least > standing - 0.008) { return vec4f(0.0, 0.0, standing, still); }
    }
    // Between whole pixels.
    let c = differ(best, 9.0);
    let l = vec2f(differ(best - vec2i(1, 0), 9.0), differ(best - vec2i(0, 1), 9.0));
    let r = vec2f(differ(best + vec2i(1, 0), 9.0), differ(best + vec2i(0, 1), 9.0));
    let bend = l + r - 2.0 * c;
    m += select(vec2f(0.0), clamp((l - r) / (2.0 * max(bend, vec2f(1e-5))), vec2f(-0.5), vec2f(0.5)), bend > vec2f(0.002));
  }
  return vec4f(m, least, still);
}
`;

// Drops directions that none of their neighbors share. What matches nothing was hidden a frame ago: it moves with the camera.
const AGREE = /* wgsl */ `${FULL}
@group(0) @binding(0) var motion: texture_2d<f32>;
@group(0) @binding(1) var camera: texture_2d<f32>;
fn at_cell(p: vec2i, back: vec2f, most: vec2i) -> vec4f { return textureLoad(motion, clamp(p - vec2i(round(back / 4.0)), vec2i(0), most), 0); }
@fragment fn main(@builtin(position) at: vec4f) -> @location(0) vec4f {
  let most = vec2i(textureDimensions(motion)) - 1;
  let turning = textureLoad(camera, vec2i(0), 0).xy / 2.0;
  var near: array<vec4f, 9>;
  for (var i = 0; i < 9; i++) {
    let p = clamp(vec2i(at.xy) + vec2i(i % 3 - 1, i / 3 - 1), vec2i(0), most);
    near[i] = textureLoad(motion, p, 0);
    let m = near[i].xy;
    var hidden = near[i].z > 0.045;
    if (!hidden && length(m) > 2.0) {
      // Its place a frame ago already belongs to something: one that stands still, or the world moving with the camera.
      let standing = at_cell(p, m, most);
      hidden = length(standing.xy) < 0.75 && standing.z < 0.03 && any(abs(m) > vec2f(4.0));
      if (!hidden && distance(m, turning) > 1.5 + 0.1 * length(turning)) {
        let world = at_cell(p, m - turning, most);
        hidden = distance(world.xy, turning) < 1.0 && world.z <= near[i].z + 0.005;
      }
    }
    if (hidden) {
      // A plain surface matches anything.
      let source = at_cell(p, turning, most);
      let still = near[i].w == 2.0 || (near[i].w == 1.0 && length(source.xy) < 0.75 && source.z < 0.03);
      near[i] = vec4f(select(turning, vec2f(0.0), still), near[i].zw);
    }
  }
  var best = near[4];
  var least = 1e9;
  for (var i = 0; i < 9; i++) {
    var sum = 0.0;
    for (var j = 0; j < 9; j++) { sum += distance(near[i].xy, near[j].xy); }
    if (sum < least - 0.01 || (i == 4 && sum <= least + 0.01)) { least = sum; best = near[i]; }
  }
  return best;
}
`;

// The motion most of the picture shares, which is the camera's, in the game's pixels. z is how badly the two frames match.
const CAMERA = /* wgsl */ `${FULL}
@group(0) @binding(0) var motion: texture_2d<f32>;
@fragment fn main(@builtin(position) at: vec4f) -> @location(0) vec4f {
  let size = vec2f(textureDimensions(motion));
  var some: array<vec3f, 77>;
  var bad = 0.0;
  for (var i = 0; i < 77; i++) {
    some[i] = textureLoad(motion, vec2i((vec2f(vec2i(i % 11, i / 11)) + 0.5) / vec2f(11.0, 7.0) * size), 0).xyz;
    bad += some[i].z / 77.0;
  }
  var best = vec2f(0.0);
  var least = 1e9;
  for (var i = 0; i < 77; i++) {
    var sum = 0.0;
    for (var j = 0; j < 77; j++) { sum += min(distance(some[i].xy, some[j].xy), 4.0); }
    if (sum < least) { least = sum; best = some[i].xy; }
  }
  return vec4f(best * 16.0, bad, 0.0);
}
`;

// One direction for every pixel of the game, so edges stay sharp and what stands still on the screen stays still.
const SPREAD = /* wgsl */ `${FULL}
@group(0) @binding(0) var now: texture_2d<f32>;
@group(0) @binding(1) var before: texture_2d<f32>;
@group(0) @binding(2) var motion: texture_2d<f32>;
@group(0) @binding(3) var smooth_edge: sampler;
@group(0) @binding(4) var camera: texture_2d<f32>;

var<private> here: array<f32, 5>;
var<private> off: array<vec2i, 5> = array<vec2i, 5>(vec2i(0, 0), vec2i(0, -1), vec2i(-1, 0), vec2i(1, 0), vec2i(0, 1));

fn differ(p: vec2f, m: vec2f) -> f32 {
  let one = 1.0 / vec2f(textureDimensions(now));
  var sum = 0.0;
  for (var i = 0; i < 5; i++) { sum += abs(here[i] - textureSampleLevel(before, smooth_edge, (p + vec2f(off[i]) - m) * one, 0.0).r); }
  return sum / 5.0;
}

@fragment fn main(@builtin(position) at: vec4f) -> @location(0) vec4f {
  let p = at.xy;
  let q = p / 8.0 - 0.5;
  let c = vec2i(floor(q));
  let f = q - floor(q);
  let most = vec2i(textureDimensions(motion)) - 1;
  var m: array<vec2f, 4>;
  for (var i = 0; i < 4; i++) { m[i] = textureLoad(motion, clamp(c + vec2i(i % 2, i / 2), vec2i(0), most), 0).xy * 2.0; }
  let middle = mix(mix(m[0], m[1], f.x), mix(m[2], m[3], f.x), f.y);
  let apart = max(max(distance(m[0], middle), distance(m[1], middle)), max(distance(m[2], middle), distance(m[3], middle)));
  let together = apart < 1.5;
  let pixel = vec2i(p);
  here[0] = textureLoad(now, pixel, 0).r;
  // Most of the picture moves as one and is done here.
  let still = abs(here[0] - textureLoad(before, pixel, 0).r) < 0.03;
  if (together && (!still || length(middle) < 1.0)) { return vec4f(middle, 0.0, 0.0); }
  let last = vec2i(textureDimensions(now)) - 1;
  for (var i = 1; i < 5; i++) { here[i] = textureLoad(now, clamp(pixel + off[i], vec2i(0), last), 0).r; }
  var best = middle;
  var least = 1e9;
  if (together) {
    least = differ(p, middle);
  } else {
    for (var i = 0; i < 4; i++) {
      let d = differ(p, m[i]);
      if (d < least) { least = d; best = m[i]; }
    }
  }
  if (!together && least > 0.06) { best = textureLoad(camera, vec2i(0), 0).xy; }
  if (still && differ(p, vec2f(0.0)) + 0.004 < least) { best = vec2f(0.0); }
  return vec4f(best, 0.0, 0.0);
}
`;

// The newest frame, moved on by the time that has passed since it. Only ever one frame's picture in each place, never a mix of two.
const SHOW = /* wgsl */ `${FULL}
struct How { size: vec2f, ahead: f32, sharpness: f32 }
@group(0) @binding(0) var now: texture_2d<f32>;
@group(0) @binding(1) var before: texture_2d<f32>;
@group(0) @binding(2) var moves: texture_2d<f32>;
@group(0) @binding(3) var moved: texture_2d<f32>;
@group(0) @binding(4) var camera: texture_2d<f32>;
@group(0) @binding(5) var mirror: sampler;
@group(0) @binding(6) var<uniform> how: How;

fn motion(p: vec2f) -> vec2f { return textureLoad(moves, clamp(vec2i(floor(p)), vec2i(0), vec2i(textureDimensions(moves)) - 1), 0).xy; }
fn motionBefore(p: vec2f) -> vec2f { return textureLoad(moved, clamp(vec2i(floor(p)), vec2i(0), vec2i(textureDimensions(moved)) - 1), 0).xy; }
fn same(a: vec2f, b: vec2f) -> bool { return distance(a, b) <= 1.5 + 0.12 * length(a); }

// Clear of the edges of anything that moves differently, which are a mix of both.
fn clear(p: vec2f, m: vec2f) -> bool {
  return same(m, motion(p)) && (length(m) < 4.0
    || (same(m, motion(p + vec2f(2.0, 0.0))) && same(m, motion(p - vec2f(2.0, 0.0))) && same(m, motion(p + vec2f(0.0, 2.0))) && same(m, motion(p - vec2f(0.0, 2.0)))));
}

struct Source { p: vec2f, old: bool }

fn source(y: vec2f, ahead: f32) -> Source {
  let m0 = motion(y);
  let s1 = y - ahead * m0;
  let m1 = motion(s1);
  let s2 = y - ahead * m1;
  let m2 = motion(s2);
  if (same(m1, m2) && clear(s2, m2)) { return Source(y - ahead * m2, false); }
  // Something in front, such as the weapon or the HUD, uncovers what was behind it. That moves with the camera.
  let g = textureLoad(camera, vec2i(0), 0).xy;
  let behindHere = distance(m0, g) <= distance(m1, g);
  let m = select(m1, m0, behindHere);
  let old = y - (1.0 + ahead) * m;
  if (all(old >= vec2f(0.0)) && all(old < vec2f(textureDimensions(moves))) && distance(motionBefore(old), m) <= 2.0 + 0.3 * length(m)) { return Source(old, true); }
  if (!behindHere) { return Source(s1, false); }
  // Seen in neither frame: stretch what is next to it.
  for (var i = 7; i > 0; i--) {
    let s = y - ahead * m * f32(i) / 8.0;
    if (clear(s, m)) { return Source(s, false); }
  }
  return Source(y, false);
}

fn light(c: vec3f) -> f32 { return c.b * 0.5 + (c.r * 0.5 + c.g); }

@fragment fn main(@builtin(position) position: vec4f) -> @location(0) vec4f {
  let game = how.size / vec2f(textureDimensions(moves));
  var place = Source(position.xy / game, false);
  // Two frames that have nothing in common, such as a cut, have no motion.
  if (how.ahead > 0.0 && textureLoad(camera, vec2i(0), 0).z < 0.1) { place = source(place.p, how.ahead); }
  let p = place.p * game;
  let one = 1.0 / how.size;
  var t: array<vec3f, 5>;
  var off = array<vec2f, 5>(vec2f(0.0, -1.0), vec2f(-1.0, 0.0), vec2f(0.0), vec2f(1.0, 0.0), vec2f(0.0, 1.0));
  for (var i = 0; i < 5; i++) {
    if (place.old) { t[i] = textureSampleLevel(before, mirror, (p + off[i]) * one, 0.0).rgb; }
    else { t[i] = textureSampleLevel(now, mirror, (p + off[i]) * one, 0.0).rgb; }
  }
  let b = t[0]; let d = t[1]; let e = t[2]; let f = t[3]; let h = t[4];
  let bL = light(b); let dL = light(d); let eL = light(e); let fL = light(f); let hL = light(h);
  // Grain and blocks from the video's compression are sharpened less than the game itself.
  let range = max(max(max(bL, dL), max(fL, hL)), eL) - min(min(min(bL, dL), min(fL, hL)), eL);
  let noise = 1.0 - 0.5 * saturate(abs(0.25 * (bL + dL + fL + hL) - eL) / max(range, 1e-5));
  let low = min(min(b, d), min(f, h));
  let high = max(max(b, d), max(f, h));
  let toLow = min(low, e) / max(4.0 * high, vec3f(1e-5));
  let toHigh = (1.0 - max(high, e)) / min(4.0 * low - 4.0, vec3f(-1e-5));
  let each = max(-toLow, toHigh);
  let lobe = max(-(0.25 - 1.0 / 16.0), min(max(each.r, max(each.g, each.b)), 0.0)) * how.sharpness * noise;
  return vec4f(saturate((lobe * (b + d + h + f) + e) / (4.0 * lobe + 1.0)), 1.0);
}
`;

const SHARPNESS = 2 ** -0.2; // as in AMD's sample
const LEVELS = 5; // from the game's own size down to 1/16

async function makeUpscaler(canvas) {
  const adapter = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' });
  const device = await adapter.requestDevice();
  const format = navigator.gpu.getPreferredCanvasFormat();
  const context = canvas.getContext('webgpu');
  context.configure({ device, format, alphaMode: 'opaque' });

  const pipeline = (code, formats, constants) => {
    const module = device.createShaderModule({ code });
    return device.createRenderPipelineAsync({
      layout: 'auto',
      vertex: { module, entryPoint: 'full' },
      fragment: { module, entryPoint: 'main', constants, targets: formats.map((format) => ({ format })) },
    });
  };
  const MOTION = 'rgba16float';
  const [read, enlarge, halve, search, refine, finer, last, agree, camera, spread, show] = await Promise.all([
    pipeline(READ, ['rgba8unorm', 'r16float']), pipeline(ENLARGE, ['rgba8unorm']), pipeline(HALVE, ['r16float']),
    device.createComputePipelineAsync({ layout: 'auto', compute: { module: device.createShaderModule({ code: SEARCH }), entryPoint: 'main' } }), pipeline(REFINE, [MOTION], { SCALE: 8 }), pipeline(REFINE, [MOTION], { SCALE: 4 }), pipeline(REFINE, [MOTION], { SCALE: 2, LAST: 1, CELL: 4 }),
    pipeline(AGREE, [MOTION]), pipeline(CAMERA, [MOTION]), pipeline(SPREAD, ['rg16float']), pipeline(SHOW, [format]),
  ]);
  const edge = device.createSampler();
  const smooth = device.createSampler({ magFilter: 'linear', minFilter: 'linear' });
  const mirror = device.createSampler({ magFilter: 'linear', minFilter: 'linear', addressModeU: 'mirror-repeat', addressModeV: 'mirror-repeat' });
  const uniform = (size) => device.createBuffer({ size, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
  const size = uniform(8), how = uniform(16);

  let made = [], key = '';
  let frames; // the newest one first, then the one before it
  let fields, calm, view, toShow, known = 0;
  let out, enlarged;

  const texture = (size, format, more = 0) => {
    const t = device.createTexture({ size, format, usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING | more });
    made.push(t);
    return t;
  };
  const resize = (from, to, upscale) => {
    made.forEach((t) => t.destroy());
    made = [];
    const level = (n, cell = 1) => from.map((x) => Math.ceil(x / 2 ** n / cell));
    frames = [0, 1].map(() => ({
      game: texture(from, 'rgba8unorm'),
      large: upscale ? texture(to, 'rgba8unorm') : null,
      light: Array.from({ length: LEVELS }, (_, n) => texture(level(n), 'r16float')),
      motion: texture(from, 'rg16float'),
    }));
    fields = Array.from({ length: LEVELS }, (_, n) => (n ? texture(level(n, n === 1 ? 4 : 2), MOTION, GPUTextureUsage.STORAGE_BINDING) : null));
    calm = texture(level(1, 4), MOTION);
    view = texture([1, 1], MOTION);
    out = upscale ? to : from;
    enlarged = upscale;
    known = 0;
    [canvas.width, canvas.height] = out;
    device.queue.writeBuffer(size, 0, new Float32Array(out));
  };
  const group = (pipeline, ...resources) => device.createBindGroup({
    layout: pipeline.getBindGroupLayout(0),
    entries: resources.map((r, binding) => ({ binding, resource: r instanceof GPUTexture ? r.createView() : r instanceof GPUBuffer ? { buffer: r } : r })),
  });
  const pass = (commands, pipeline, group, ...targets) => {
    const p = commands.beginRenderPass({ colorAttachments: targets.map((t) => ({ view: t.createView(), loadOp: 'clear', storeOp: 'store' })) });
    p.setPipeline(pipeline);
    p.setBindGroup(0, group);
    p.draw(3);
    p.end();
  };

  return {
    device,
    /// A new frame. `follows`: it comes right after the one before, so the motion between them is worth finding.
    take(frame, width, height, upscale, follows) {
      const from = [frame.displayWidth, frame.displayHeight];
      const k = [from, width, height, upscale].join();
      if (k !== key) { resize(from, [width, height], upscale); key = k; }
      frames.reverse();
      const [now, before] = frames;
      const commands = device.createCommandEncoder();
      // Read right where the video decoder left it, without a copy.
      pass(commands, read, group(read, device.importExternalTexture({ source: frame })), now.game, now.light[0]);
      if (upscale) pass(commands, enlarge, group(enlarge, now.game, edge, size), now.large);
      device.queue.submit([commands.finish()]);
      toShow = group(show, now.large ?? now.game, before.large ?? before.game, now.motion, before.motion, view, mirror, how);
      known = follows === undefined ? 0 : known + 1;
      this.moving = follows === true && known > 1;
    },
    /// Finds how everything moved between the last two frames.
    follow() {
      const [now, before] = frames;
      const commands = device.createCommandEncoder();
      for (let n = 1; n < LEVELS; n++) pass(commands, halve, group(halve, now.light[n - 1]), now.light[n]);
      if (this.moving) {
        const p = commands.beginComputePass();
        p.setPipeline(search);
        p.setBindGroup(0, group(search, now.light[4], before.light[4], edge, fields[4]));
        p.dispatchWorkgroups(Math.ceil(fields[4].width / 4), Math.ceil(fields[4].height / 4));
        p.end();
        pass(commands, camera, group(camera, fields[4]), view);
        for (const [n, p] of [[3, refine], [2, finer]]) pass(commands, p, group(p, now.light[n], before.light[n], edge, fields[n + 1], view), fields[n]);
        pass(commands, last, group(last, now.light[1], before.light[1], edge, fields[2], view), fields[1]);
        pass(commands, agree, group(agree, fields[1], view), calm);
        pass(commands, spread, group(spread, now.light[0], before.light[0], calm, smooth, view), now.motion);
      }
      device.queue.submit([commands.finish()]);
    },
    /// Shows the newest frame, moved on by `ahead` of the time between two frames.
    show(ahead) {
      device.queue.writeBuffer(how, 0, new Float32Array([...out, this.moving ? ahead : 0, enlarged ? SHARPNESS : 0]));
      const commands = device.createCommandEncoder();
      pass(commands, show, toShow, context.getCurrentTexture());
      device.queue.submit([commands.finish()]);
    },
    close() { device.destroy(); },
  };
}
