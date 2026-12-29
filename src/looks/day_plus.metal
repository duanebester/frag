// Day+: the usual daylight with real surfaces, one body of air and a camera's
// response to bright light. Everything is worked out in scene light, where 1
// is a white wall under a plain sky, and `develop` turns it into a picture at
// the very end. Nothing here grades Day's finished colors.

// Paired with SUN and SKY in `gfx/skyline.metal` and `geom/canvas.zig`. The
// bounced light is baked with them, so this look has to be lit by them too.
constant half3 SUN = half3(1.95, 1.62, 1.22);
constant half3 SKY = half3(0.40, 0.56, 0.84);
constant half3 AMBER = half3(0.90, 0.50, 0.03);

// ---- Air ----

// What a metre of air scatters: small particles, mostly blue, and pale haze.
// A white sun shining through `DEEP` metres of it arrives within a few percent
// of SUN's color, and the sky it makes lights the ground about as SKY does.
constant float3 BLUE_AIR = 0.0062 * float3(0.175, 0.41, 1.0);
constant float PALE_AIR = 0.0026;
constant float DEEP = 60.0;

struct Air { half3 light; half3 clear; };

// What `metres` of air add along a ray, and how much of the light behind them
// they let through. The sky is this air with nothing behind it, so a far tower
// fades into exactly the color of the sky beside it.
static Air air(float3 ray, float3 to_sun, float metres) {
    half3 blue_share = half3(BLUE_AIR / (BLUE_AIR + PALE_AIR));
    half facing = half(dot(ray, to_sun));
    half blue = 0.225h * (1.0h + facing * facing);
    half beam = 1.5625h - 1.5h * facing;
    half pale = 0.131h / (beam * sqrt(beam));
    half3 once = SUN * mix(half3(pale), half3(blue), blue_share);
    half3 clear = half3(exp(-(BLUE_AIR + PALE_AIR) * metres));
    return { (once + SKY) * (1.0h - clear), clear };
}

static half3 sky(float3 ray, float3 to_sun) {
    return air(ray, to_sun, DEEP / (max(ray.z, 0.0) + 0.06)).light;
}

// About the same for reflections, where only its fall toward the zenith shows.
static half3 overhead(half rise) {
    return SKY * (1.5h - 1.1h * rise);
}

// ---- Film ----

// After AgX: mix the channels a little, bend each one along an S in stops,
// and mix them back. Bright light eases into white instead of clipping.
constant half3x3 INSET = half3x3(half3(0.8425, 0.0423, 0.0424), half3(0.0784, 0.8785, 0.0784), half3(0.0792, 0.0792, 0.8791));
// The way back is a tenth more saturated, or sunlit concrete loses its warmth.
constant half3x3 OUTSET = half3x3(half3(1.2953, -0.0795, -0.0796), half3(-0.1874, 1.1875, -0.1874), half3(-0.1080, -0.1080, 1.2671));

// An S over the stops of light, 1 / (1 + 2^(-1.25 * (stops above 0.28))), from
// square roots alone. Its result still has to be squared. AgX uses 2.2 there,
// but that would cost two more logarithms per channel in every pixel.
template <typename T> static T bend(T light) {
    T power = light * sqrt(sqrt(light));
    return 1.03h * power / (power + 0.208h);
}

static half3 develop(half3 light) {
    half3 shown = saturate(OUTSET * bend(INSET * light));
    return shown * shown;
}

// Team and route paint. The curve alone turns bright red and yellow pale, so
// mostly bend its strongest channel and keep the others in proportion.
// `sign` is how much of a pixel is such paint.
static half3 develop_paint(half3 light, half sign) {
    half peak = max(max(light.r, light.g), max(light.b, 1e-3h));
    half bent = min(bend(peak), 1.0h);
    return mix(develop(light), light * (bent * bent / peak), 0.88h * sign);
}

// ---- Surfaces ----

struct Skin {
    half3 color;
    half rough; // 0 mirrors, 1 is chalk
    half shine; // what it reflects head on
};

struct Light {
    float3 to_sun;
    half sun;      // with the surface's angle and shadows
    half3 ambient;
    half open;     // how much of the sky is in view
};

// Sunlight and sky on a surface: a matte part, a highlight as wide as the
// surface is rough, and more of `above` mirrored toward grazing angles.
static half3 lit(Skin skin, float3 normal, float3 view, Light light, half3 above) {
    half facing = half(saturate(-dot(normal, view)));
    float3 halfway = normalize(light.to_sun - view);
    // Halves cannot hold how close to 1 this gets on the smoothest panes.
    float across = saturate(dot(normal, halfway));
    float a = float(skin.rough * skin.rough);
    float spread = a / (across * across * (a * a - 1.0) + 1.0);
    half toward = half(saturate(dot(light.to_sun, halfway)));
    half highlight = half(min(spread * spread, 500.0)) / (max(toward * toward, 0.1h) * (4.0h * skin.rough + 2.0h));

    // How much a rough surface mirrors of what is around it, after Karis.
    half4 r = skin.rough * half4(-1.0, -0.0275, -0.572, 0.022) + half4(1.0, 0.0425, 1.04, -0.04);
    half grazing = min(r.x * r.x, exp2(-9.28h * facing)) * r.x + r.y;
    half mirrored = saturate(skin.shine * (r.z - 1.04h * grazing) + r.w + 1.04h * grazing);
    half rise = half(view.z - 2.0 * dot(view, normal) * normal.z);
    half up = light.open * saturate(0.5h + rise / (skin.rough + 0.04h));
    half3 around = mix(light.ambient, above, up);
    half3 beam = SUN * light.sun;
    return skin.color * (1.0h - mirrored) * (beam + light.ambient) + beam * (skin.shine * highlight) + around * mirrored;
}

// Smoothly blended random numbers, one per whole step of `p`. 16-bit integers
// cost far less here than `random`, which every pixel would call four times.
static half noise(float2 p) {
    float2 cell = floor(p);
    ushort2 at = ushort2(int2(cell));
    ushort4 bits = ushort4(at.x, at.x + 1, at.x, at.x + 1) * ushort(40503) + ushort4(at.y, at.y, at.y + 1, at.y + 1) * ushort(27213);
    bits = (bits ^ (bits >> 7)) * ushort(23357);
    bits = (bits ^ (bits >> 8)) * ushort(11291);
    half4 corner = half4(bits >> 6) * (1.0h / 1023.0h);
    half2 f = half2(p - cell);
    f = f * f * (3.0h - 2.0h * f);
    half2 side = mix(corner.xz, corner.yw, f.x);
    return mix(side.x, side.y, f.y);
}

// Noise from -0.5 to 0.5 with `per_metre` bumps. It fades to its average
// before a bump gets as small as two pixels, or far walls would shimmer and
// hide whoever moves in front of them. Past that it also costs nothing.
static half grain(float2 p, float per_metre, float pixel) {
    float seen = saturate(2.0 - 4.0 * per_metre * pixel);
    return seen > 0.0 ? (noise(p * per_metre) - 0.5h) * half(seen) : 0.0h;
}

// Panels cast against boards: a gap around each, four tie holes, blotches as
// large as a hand and pores up close. All of it averages to Day's white.
static Skin concrete(float2 p, float2 step, float pixel, bool upright) {
    half blotch = grain(p, 2.3, pixel);
    half pores = grain(p, 170.0, pixel);
    Skin skin = { half3(0.84, 0.84, 0.82) * (1.0h + 0.12h * blotch + 0.10h * pores), 0.86h + 0.12h * blotch, 0.04h };
    if (!upright) return skin;
    float2 cell = p / float2(2.5, 1.3);
    float2 width = step / float2(2.5, 1.3);
    float gap = max(bars(cell.x, 0.007, width.x), bars(cell.y, 0.013, width.y));
    half tone = half(random(floor(cell) + 0.5)) - 0.5h;
    float2 hole = (abs(fract(cell) - 0.5) - float2(0.30, 0.25)) * float2(2.5, 1.3);
    float tie = saturate((0.028 - length(hole)) / max(pixel, 0.004) + 0.5) * saturate(0.03 / pixel);
    skin.color *= (1.0h + 0.05h * tone) * (1.0h - 0.42h * half(max(gap, tie)));
    return skin;
}

// Power-floated slabs: harder and smoother than the walls, worn unevenly, so
// the sun and the sky smear across them. Route arrows are painted on top.
static Skin slabs(float2 p, float2 step, float pixel, half arrow) {
    float2 cell = p / 2.0;
    float2 width = step / 2.0;
    half gap = half(max(bars(cell.x, 0.008, width.x), bars(cell.y, 0.008, width.y)));
    half worn = 1.3h * grain(p, 1.3, pixel);
    half specks = grain(p, 150.0, pixel);
    half tone = half((random(floor(cell)) - 0.5) * saturate(1.5 - 2.0 * max(width.x, width.y)));
    half3 color = half3(0.62, 0.64, 0.66) * ((1.0h + 0.10h * tone + 0.12h * worn + 0.14h * specks) * (1.0h - 0.45h * gap));
    return { mix(color, AMBER, arrow), mix(0.30h + 0.30h * worn + 0.3h * gap, 0.55h, arrow), 0.05h };
}

// Painted steel for the team ends, thicker matte paint for the ways up. Their
// colors stay even: they are signs first and surfaces second.
static Skin paint(uint material, float2 p, float pixel) {
    half peel = grain(p, 26.0, pixel);
    if (material == YELLOW) return { AMBER * (1.0h + 0.06h * peel), 0.52h + 0.1h * peel, 0.04h };
    half3 color = material == BLUE ? half3(0.04, 0.28, 0.80) : half3(0.78, 0.03, 0.02);
    return { color, 0.34h + 0.08h * peel, 0.04h };
}

// The two directions along a surface. One axis is dropped, so a round wall
// changes sides at 45 degrees but nothing stretches by more than 1.4.
static float2 along(float3 p, float3 normal) {
    float3 size = abs(normal);
    if (size.z > 0.7) return p.xy;
    return size.x > size.y ? p.yz : p.xz;
}

float3 paint_map(MapPoint p) {
    if (p.material == LAMP) return float3(develop(half3(6.0, 5.4, 4.4)));
    float2 place = along(p.rest, p.normal);
    float2 step = along(fwidth(p.rest), p.normal);
    float pixel = max(max(step.x, step.y), 1e-4);
    bool painted = p.material >= YELLOW && p.material <= RED;
    Skin skin;
    if (painted) skin = paint(p.material, place, pixel);
    else if (p.material == FLOOR) skin = slabs(place, step, pixel, half(p.arrow));
    else {
        // Round walls touch the axes too, but their normals keep turning.
        float3 turn = fwidth(p.normal);
        skin = concrete(place, step, pixel, max(abs(p.normal.x), abs(p.normal.y)) > 0.999 && turn.x + turn.y < 1e-4);
    }

    // Bounced light only ever adds to SKY's share, so the channel with the
    // least of it says how much sky there can be at most.
    half3 ambient = half3(p.ambient);
    half3 share = ambient / SKY;
    Light light = { p.to_sun, half(p.sun), ambient, saturate(min(share.r, min(share.g, share.b))) };
    half3 above = mix(overhead(half(saturate(reflect(p.view, p.normal).z))), SKY, skin.rough);
    Air between = air(p.view, p.to_sun, p.distance);
    // Blue air would turn red paint pink, so that gets gray air as bright.
    half sign = painted ? 1.0h : half(p.arrow);
    if (p.material != BLUE) between.light = mix(between.light, half3(dot(between.light, half3(0.21, 0.72, 0.07))), sign);
    half3 color = lit(skin, p.normal, p.view, light, above) * between.clear + between.light;
    return float3(sign > 0.0h ? develop_paint(color, sign) : develop(color));
}

// The same towers as Day's, number for number, with panes that mirror the sky
// and sit a little askew, so the sun catches some of them. The brick is redder
// than Day's, because this air turns it pink from afar.
float3 paint_city(MapPoint p) {
    half3 stone = mix(half3(0.80, 0.82, 0.84), half3(0.62, 0.68, 0.76), half(random(float2(p.seed, 3))));
    if (random(float2(p.seed, 9)) > 0.86) stone = half3(0.78, 0.36, 0.17);
    half3 light = SUN * half(p.sun) + SKY * half(0.75 + 0.25 * p.normal.z);
    half3 color = stone * light;
    if (p.material == WINDOWS) {
        float across = dot(p.world.xy, float2(-p.normal.y, p.normal.x));
        float2 cell = float2(across / mix(1.6, 4.2, random(float2(p.seed, 1))), p.world.z / 3.4);
        float2 width = fwidth(cell);
        float glass = bars(cell.x, mix(0.62, 0.94, random(float2(p.seed, 5))), width.x)
                    * bars(cell.y, mix(0.50, 0.80, random(float2(p.seed, 7))), width.y);
        float near = 1.0 - saturate(2.5 * max(width.x, width.y));
        float room = (random(floor(cell) + p.seed) - 0.5) * near;
        float3 askew = normalize(p.normal + 0.03 * room * float3(-p.normal.y, p.normal.x, 1.0));
        float3 ray = reflect(p.view, askew);
        half clear = 1.0h - half(saturate(dot(ray, askew)));
        half mirrored = 0.14h + 0.86h * clear * clear * clear * clear;
        half glint = half(smoothstep(0.985, 0.998, dot(ray, p.to_sun)));
        half3 pane = half3(0.13, 0.15, 0.16) * half(1.0 + 1.2 * room) * light;
        color = mix(color, pane + mirrored * (overhead(half(saturate(ray.z))) + 12.0h * glint * SUN), half(glass));
    }
    Air between = air(p.view, p.to_sun, p.distance);
    return float3(develop(color * between.clear + between.light));
}

float3 paint_sky(SkyPoint p) {
    // Clouds are lit by the same sun and hang behind the same air.
    float facing = dot(p.ray, p.to_sun);
    half glow = half(saturate(facing));
    glow *= glow;
    half3 color = mix(sky(p.ray, p.to_sun), SUN * (0.65h + 0.6h * glow * glow) + SKY, half(1.3 * p.cloud));
    return float3(develop(color + 14.0h * SUN * half(smoothstep(0.9992, 0.9996, facing))));
}

// Satin armor over a dull suit. Like Day, no air dims a player and the shade
// never does either, so nobody is harder to see at a distance or in a tunnel.
float3 paint_player(PlayerPoint p) {
    half3 tint = half3(p.tint);
    half edge = half(p.edge);
    bool armor = max(tint.r, tint.b) > 0.2h;
    Skin skin = { (armor ? 0.7h : 0.45h) * tint, armor ? 0.38h : 0.85h, armor ? 0.04h : 0.03h };
    half3 fill = (0.4h * SKY + (armor ? 0.5h : 1.5h)) * half(0.9 + 0.3 * p.normal.z);
    Light light = { p.to_sun, half(p.sun), fill, 0.3h };
    half3 color = lit(skin, p.normal, p.view, light, SKY) + SKY * (0.3h * edge * edge * edge);
    color = mix(color, 2.0h * mix(tint, half3(1.0), 0.55h), half(p.glow));
    half3 flare = p.shielded ? half3(0.5, 1.5, 2.0) * (0.35h + 1.2h * edge) : half3(2.0, 0.9, 0.3);
    color = mix(color, flare, half(p.hit) * (p.shielded ? 0.35h + 0.6h * edge : 0.75h));
    return float3(armor ? develop_paint(color, 1.0h) : develop(color));
}

// The same light on the gun, which is satin metal all over.
float3 paint_gun(GunPoint p) {
    if (p.flash) return float3(develop(mix(half3(3.0, 1.5, 0.5), half3(9.0, 8.6, 7.6), half(saturate(1.0 - 12.0 * p.to_muzzle)))));
    half3 tint = half3(p.tint);
    Skin skin = { tint, 0.42h, 0.06h };
    Light light = { p.to_sun, half(p.sun), (0.4h * SKY + 0.4h) * half(0.9 + 0.4 * p.up), half(0.3 + 0.4 * p.open) };
    half3 color = lit(skin, p.normal, p.view, light, SKY);
    return float3(develop(color + (0.08h + tint) * half3(3.0, 1.65, 0.6) * half(p.shot)));
}
