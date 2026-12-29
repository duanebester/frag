
// What a look file is given (`look.zig`). This goes in front of its text, in
// one namespace with it, so nothing there clashes with the game's shaders.
namespace look {

// What a surface is made of. Yellow leads up, blue and red are home.
constant uint WHITE = 0, YELLOW = 1, BLUE = 2, RED = 3, FLOOR = 4, WINDOWS = 5, TRIM = 6, LAMP = 8;

// Distances are metres, z points up, and `day` is the color that the usual
// look gives the same pixel. Reading it costs what the usual look costs.

struct MapPoint {
    float3 world;
    float3 normal;
    float3 view;     // from the eye to here, of length 1
    float distance;  // along the view
    float sun;       // 0 in shade or facing away, 1 facing the sun
    float3 ambient;  // light from the sky and from sunlit walls nearby
    uint material;
    float seed;      // differs from tower to tower in the city
    float3 day;
    float3 to_sun;   // direction before the surface angle and shadows
    float arrow;     // coverage of a route marking on the floor
    float3 rest;     // `world` before the piece slid, so a pattern moves with it
};

struct SkyPoint {
    float3 ray;      // from the eye outward, of length 1
    float3 to_sun;
    float cloud;     // 0 to 0.45
    float3 day;
};

struct PlayerPoint {
    float3 world;
    float3 normal;
    float edge;      // 0 facing the eye, 1 along the outline
    float sun;
    float3 tint;     // the team's color on armor, nearly black elsewhere
    float glow;      // 1 on the visor and on fresh debris
    float hit;       // 1 when just hit, fading to 0
    bool shielded;
    float3 day;
    float3 view;     // from the eye to here, of length 1
    float3 to_sun;
};

struct GunPoint {
    float3 local;    // metres from the grip, x to the front, z up
    float3 normal;
    float edge;
    float up;        // 1 facing the sky, -1 facing the ground
    float sun;
    float3 tint;     // the gun file's color
    float shot;      // light from the shot just fired
    bool flash;      // the flash itself, in front of the muzzle
    float to_muzzle; // metres
    float3 day;
    float3 view;     // from the eye to here, of length 1
    float3 to_sun;
    float open;      // how much sun reaches the gun, whichever way it faces
};

// One round puff of a blast. Many overlap. Alpha 0 leaves a pixel out.
struct SmokePoint {
    float2 place;    // -1 to 1 across the puff
    float heat;      // 1 is fire, 0 is smoke
    float seed;      // 0 to 1, differs from puff to puff
    float opacity;   // falls to 0 as the puff fades
    float height;    // metres above the ground
    float4 day;
};

// A number from 0 to 1 that looks random and is always the same for `p`.
static float random(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

// Repeating bars, `duty` of each step wide. Pass `fwidth(x)` as `width`, and
// far ones fade instead of shimmering.
static float bars(float x, float duty, float width) {
    width = max(width, 1e-4);
    float2 edge = float2(x - 0.5 * width, x + 0.5 * width);
    float2 area = floor(edge) * duty + min(fract(edge), duty);
    return saturate((area.y - area.x) / width);
}
