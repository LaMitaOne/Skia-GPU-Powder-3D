{*******************************************************************************
  SkiaPowder3DShaders v1.0 (GLSL 4.30 Compute Shader Sources)
********************************************************************************
  Pure GLSL source provider for TSkiaGPUPowder3D (uSkiaPowder3D.pas).

  Every shader is returned by a FUNCTION (function SRC_...: AnsiString) instead
  of a long typed string constant, so the Delphi compiler never has to fold
  huge constant concatenations. The sources are assembled from small chunks so
  they can be reviewed, diffed and patched line by line.

  The simulation pipeline runs five compute passes per frame:

    1. SRC_COMMANDS  (96x80x96 voxels, 24x20x24 workgroups of 4x4x4)
       Applies the CPU command list (brush strokes, clear, 3D presets) to the
       CURRENT voxel grid. Every voxel evaluates the full command list, which
       makes the pass deterministic and race-free (last command wins).

    2. SRC_DETONATE  (same dispatch)
       The 3D explosion system. Applies the blast spheres queued during the
       previous frame (sphere damage, ignition, knockback velocity, 3D crater
       carving) and detects fresh detonations (nitro / gunpowder touching fire
       or lava, lava building pressure under a solid cap) into a ping-pong
       blast queue for the next frame.

    3. SRC_PLAN  (same dispatch)
       Computes every dynamic voxel's movement intent for this frame and
       atomically claims the destination cell (atomicCompSwap on a claim SSBO):
         - Powders fall along -Y and slide diagonally into all 8 horizontal
           directions -> real 3D sand cones.
         - Liquids fall, displace lighter liquids/gases by density
           (Lava > Water > Nitro > Oil) and spread horizontally.
         - Gases rise along +Y, swirl sideways and dissipate.
       Claims never mutate the grid, so a lost claim simply means "stay".

    4. SRC_PHYSICS  (same dispatch)
       Resolves the claims into the NEXT voxel grid (ping-pong SSBO) and runs
       the receiver-side cellular-automata reactions (all 18 materials of the
       2D reference lifted into 3D). The consistency protocol is:
         Arrival  at i : cl[i] = m  AND (cl[m] free OR mutual swap pair)
         Departure of i: cl[t(i)] = i AND cl[i] free
       Both endpoints evaluate the identical predicate, so matter can never
       be duplicated or destroyed. The mutual-swap case (a falling powder and a
       rising gas claiming each other) executes the exchange directly; without
       it such pairs would block each other forever.

    5. SRC_RENDER  (16x16 per workgroup, one invocation per output pixel)
       Per-pixel 3D DDA voxel raymarcher with the CHAOS particle look: soft
       round splats with depth absorption for liquids/gases, surface-culled
       opaque voxels with directional light + ambient occlusion + rim glow, a
       glowing glass box wireframe and the 3D cursor preview sphere. Also
       writes the mouse-pick result (hit voxel + surface normal + ground
       plane fallback) into a small SSBO for the CPU-side brush.

  NVIDIA GLSL compatibility (learned from uSkiaGPULiquid):
    - No variable is named "packed" (reserved layout-qualifier keyword that
      NVIDIA rejects with error C0000 while AMD tolerates it).
    - No dynamic vector/matrix component indexing (expanded to if-chains).

  Author:  Lara Miriam Tamy Reschke
  License: MIT

  v 0.2  - gases burn out while moving, coherent rotation seed + liquid
           surface damping, wall/wood statics propagation + rubble collapse.

*******************************************************************************}
unit uSkiaPowder3DShaders;

interface

// Applies the CPU command list (brush / clear / presets) to the current grid.
function SRC_COMMANDS: AnsiString;

// 3D explosion pass: applies queued blasts + queues fresh detonations.
function SRC_DETONATE: AnsiString;

// Movement intents + atomic destination claims.
function SRC_PLAN: AnsiString;

// Claim resolution into the ping-pong grid + receiver-side reactions.
function SRC_PHYSICS: AnsiString;

// Per-pixel 3D DDA raymarcher + mouse pick.
function SRC_RENDER: AnsiString;

implementation

{------------------------------------------------------------------------------
  Shared GLSL block: grid constants, material ids, voxel packing, helpers.
  Concatenated into every SRC_ shader below.
------------------------------------------------------------------------------}
function GLSL_COMMON: AnsiString;
begin
  Result := '';
  Result := Result + '// ---------------------------------------------------------------------------'#10;
  Result := Result + '// Shared constants & helpers (must match the Delphi side of uSkiaPowder3D.pas)'#10;
  Result := Result + '// ---------------------------------------------------------------------------'#10;
  Result := Result + ''#10;
  Result := Result + '// Grid dimensions.'#10;
  Result := Result + 'const int GRID_X = 96;'#10;
  Result := Result + 'const int GRID_Y = 80;'#10;
  Result := Result + 'const int GRID_Z = 96;'#10;
  Result := Result + ''#10;
  Result := Result + '// Material ids - the order is identical to TMaterialType in uSkiaPowder.pas.'#10;
  Result := Result + 'const uint MAT_EMPTY = 0u;'#10;
  Result := Result + 'const uint MAT_SAND = 1u;'#10;
  Result := Result + 'const uint MAT_WATER = 2u;'#10;
  Result := Result + 'const uint MAT_WALL = 3u;'#10;
  Result := Result + 'const uint MAT_WOOD = 4u;'#10;
  Result := Result + 'const uint MAT_FIRE = 5u;'#10;
  Result := Result + 'const uint MAT_POWDER = 6u;'#10;
  Result := Result + 'const uint MAT_NITRO = 7u;'#10;
  Result := Result + 'const uint MAT_GLITCH = 8u;'#10;
  Result := Result + 'const uint MAT_TAP = 9u;'#10;
  Result := Result + 'const uint MAT_ERASER = 10u;'#10;
  Result := Result + 'const uint MAT_OIL = 11u;'#10;
  Result := Result + 'const uint MAT_LAVA = 12u;'#10;
  Result := Result + 'const uint MAT_STEAM = 13u;'#10;
  Result := Result + 'const uint MAT_ACID = 14u;'#10;
  Result := Result + 'const uint MAT_SALT = 15u;'#10;
  Result := Result + 'const uint MAT_PLANT = 16u;'#10;
  Result := Result + 'const uint MAT_ICE = 17u;'#10;
  Result := Result + ''#10;
  Result := Result + '// Linear voxel index (x fastest, then y, then z).'#10;
  Result := Result + 'uint voxIndex(ivec3 p) {'#10;
  Result := Result + '  return uint(p.x + GRID_X * (p.y + GRID_Y * p.z));'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'ivec3 voxCoord(uint idx) {'#10;
  Result := Result + '  int i = int(idx);'#10;
  Result := Result + '  return ivec3(i % GRID_X, (i / GRID_X) % GRID_Y, i / (GRID_X * GRID_Y));'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'bool inBounds(ivec3 p) {'#10;
  Result := Result + '  return p.x >= 0 && p.x < GRID_X && p.y >= 0 && p.y < GRID_Y && p.z >= 0 && p.z < GRID_Z;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Packed 32-bit voxel layout (the voxel SSBO stores one uint per voxel):'#10;
  Result := Result + '//   [0..4]   material id'#10;
  Result := Result + '//   [5..12]  life (fire / steam lifespan)'#10;
  Result := Result + '//   [13..19] velocity (explosion knockback)'#10;
  Result := Result + '//   [20..24] tap spawn material (clone source)'#10;
  Result := Result + '//   [25..31] integrity (structural HP against blasts)'#10;
  Result := Result + 'uint packVox(uint mat, uint life, uint vel, uint spawn, uint integ) {'#10;
  Result := Result + '  return (mat & 31u) | ((life & 255u) << 5) | ((vel & 127u) << 13)'#10;
  Result := Result + '       | ((spawn & 31u) << 20) | ((integ & 127u) << 25);'#10;
  Result := Result + '}'#10;
  Result := Result + 'uint voxMat(uint v) { return v & 31u; }'#10;
  Result := Result + 'uint voxLife(uint v) { return (v >> 5) & 255u; }'#10;
  Result := Result + 'uint voxVel(uint v) { return (v >> 13) & 127u; }'#10;
  Result := Result + 'uint voxSpawn(uint v) { return (v >> 20) & 31u; }'#10;
  Result := Result + 'uint voxInteg(uint v) { return (v >> 25) & 127u; }'#10;
  Result := Result + 'uint setVoxLife(uint v, uint life) { return (v & ~(255u << 5)) | ((life & 255u) << 5); }'#10;
  Result := Result + 'uint setVoxVel(uint v, uint vel) { return (v & ~(127u << 13)) | ((vel & 127u) << 13); }'#10;
  Result := Result + 'uint setVoxSpawn(uint v, uint spawn) { return (v & ~(31u << 20)) | ((spawn & 31u) << 20); }'#10;
  Result := Result + 'uint setVoxInteg(uint v, uint integ) { return (v & ~(127u << 25)) | ((integ & 127u) << 25); }'#10;
  Result := Result + ''#10;
  Result := Result + '// Material classification (mirrors TMaterialState of the 2D reference).'#10;
  Result := Result + 'bool isPowderMat(uint m) {'#10;
  Result := Result + '  return m == MAT_SAND || m == MAT_POWDER || m == MAT_SALT;'#10;
  Result := Result + '}'#10;
  Result := Result + 'bool isLiquidMat(uint m) {'#10;
  Result := Result + '  return m == MAT_WATER || m == MAT_NITRO || m == MAT_OIL || m == MAT_LAVA || m == MAT_ACID;'#10;
  Result := Result + '}'#10;
  Result := Result + 'bool isGasMat(uint m) {'#10;
  Result := Result + '  return m == MAT_FIRE || m == MAT_STEAM;'#10;
  Result := Result + '}'#10;
  Result := Result + 'bool isSolidMat(uint m) {'#10;
  Result := Result + '  return m == MAT_WALL || m == MAT_WOOD || m == MAT_PLANT || m == MAT_ICE'#10;
  Result := Result + '      || m == MAT_GLITCH || m == MAT_TAP || m == MAT_ERASER;'#10;
  Result := Result + '}'#10;
  Result := Result + 'bool isDynMat(uint m) {'#10;
  Result := Result + '  return isPowderMat(m) || isLiquidMat(m) || isGasMat(m);'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Relative densities (identical to the 2D reference: Lava > Water > Nitro > Oil).'#10;
  Result := Result + 'uint densityOf(uint m) {'#10;
  Result := Result + '  if (m == MAT_SAND || m == MAT_POWDER || m == MAT_SALT) return 50u;'#10;
  Result := Result + '  if (m == MAT_WATER) return 40u;'#10;
  Result := Result + '  if (m == MAT_WALL || m == MAT_WOOD || m == MAT_PLANT || m == MAT_ICE'#10;
  Result := Result + '      || m == MAT_GLITCH || m == MAT_TAP || m == MAT_ERASER) return 100u;'#10;
  Result := Result + '  if (m == MAT_FIRE) return 1u;'#10;
  Result := Result + '  if (m == MAT_NITRO) return 35u;'#10;
  Result := Result + '  if (m == MAT_OIL) return 30u;'#10;
  Result := Result + '  if (m == MAT_LAVA) return 60u;'#10;
  Result := Result + '  if (m == MAT_STEAM) return 5u;'#10;
  Result := Result + '  if (m == MAT_ACID) return 38u;'#10;
  Result := Result + '  return 0u;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Flammability (how easily a material catches fire).'#10;
  Result := Result + 'uint flammableOf(uint m) {'#10;
  Result := Result + '  if (m == MAT_WOOD) return 5u;'#10;
  Result := Result + '  if (m == MAT_POWDER) return 10u;'#10;
  Result := Result + '  if (m == MAT_NITRO) return 15u;'#10;
  Result := Result + '  if (m == MAT_OIL) return 8u;'#10;
  Result := Result + '  if (m == MAT_PLANT) return 3u;'#10;
  Result := Result + '  return 0u;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Structural HP of solids against blasts (2D reference values).'#10;
  Result := Result + 'uint integrityOf(uint m) {'#10;
  Result := Result + '  if (m == MAT_WALL) return 100u;'#10;
  Result := Result + '  if (m == MAT_WOOD) return 40u;'#10;
  Result := Result + '  if (m == MAT_PLANT) return 10u;'#10;
  Result := Result + '  if (m == MAT_ICE) return 30u;'#10;
  Result := Result + '  return 0u;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// PCG uint hash (same as uSkiaGPULiquid) - no float precision artifacts.'#10;
  Result := Result + 'uint pcgHash(uint s) {'#10;
  Result := Result + '  s = s * 747796405u + 2891336453u;'#10;
  Result := Result + '  uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;'#10;
  Result := Result + '  return (w >> 22u) ^ w;'#10;
  Result := Result + '}'#10;
  Result := Result + 'float rnd01(uint s) { return float(pcgHash(s)) * (1.0 / 4294967295.0); }'#10;
  Result := Result + ''#10;
  Result := Result + '// Fresh cell with the default properties of the given material.'#10;
  Result := Result + 'uint makeVox(uint mat, uint rndSeed) {'#10;
  Result := Result + '  uint life = 0u;'#10;
  Result := Result + '  if (mat == MAT_FIRE) life = 28u + (rndSeed % 18u);'#10;
  Result := Result + '  else if (mat == MAT_STEAM) life = 90u;'#10;
  Result := Result + '  else if (mat == MAT_LAVA) life = 255u; // lava never cools naturally (2D behaviour)'#10;
  Result := Result + '  uint spawn = (mat == MAT_TAP) ? MAT_TAP : MAT_EMPTY; // MAT_TAP = "nothing learned yet"'#10;
  Result := Result + '  return packVox(mat, life, 0u, spawn, integrityOf(mat));'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// The 6 face neighbours.'#10;
  Result := Result + 'const ivec3 NEIGH6[6] = ivec3[6]('#10;
  Result := Result + '  ivec3(1, 0, 0), ivec3(-1, 0, 0), ivec3(0, 1, 0),'#10;
  Result := Result + '  ivec3(0, -1, 0), ivec3(0, 0, 1), ivec3(0, 0, -1));'#10;
  Result := Result + ''#10;
  Result := Result + '// Claim buffer encoding: CLAIM_NONE = unclaimed, otherwise (voxelIndex << 1) | swapFlag.'#10;
  Result := Result + 'const uint CLAIM_NONE = 0xFFFFFFFFu;'#10;
  Result := Result + ''#10;
  Result := Result + '// Direction code <-> 27-neighbourhood offset. Code 13 == (0,0,0) == "stay".'#10;
  Result := Result + 'uint dirCode(ivec3 d) {'#10;
  Result := Result + '  return uint((d.x + 1) + 3 * (d.y + 1) + 9 * (d.z + 1));'#10;
  Result := Result + '}'#10;
  Result := Result + 'ivec3 dirOffset(uint c) {'#10;
  Result := Result + '  int t = int(c);'#10;
  Result := Result + '  return ivec3(t % 3 - 1, (t / 3) % 3 - 1, t / 9 - 1);'#10;
  Result := Result + '}'#10;
  Result := Result + 'const uint DIR_STAY = 13u;'#10;
end;

{------------------------------------------------------------------------------
  SRC_COMMANDS: applies the CPU-side command list to the CURRENT grid.

  Command record = 8 uints:
    [0]    type: 1 = sphere, 2 = clear, 3 = box, 4 = hollow cylinder shell (Y axis)
    [1..6] parameters, [7] material id
    sphere: center x/y/z, radius*4 (fixed point), flags (bit0 = scattered spray)
    box:    x0 x1 y0 y1 z0 z1
    shell:  centerX centerZ y0 y1 outerRadius*4 innerRadius*4
------------------------------------------------------------------------------}
function SRC_COMMANDS: AnsiString;
begin
  Result := '';
  Result := Result + '#version 430'#10;
  Result := Result + 'layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;'#10;
  Result := Result + 'layout(std430, binding = 0) buffer Voxels { uint vx[]; };'#10;
  Result := Result + 'layout(std430, binding = 4) readonly buffer Commands { uint cmdBuf[]; };'#10;
  Result := Result + 'uniform uint uFrame;'#10;
  Result := Result + 'uniform int uCmdCount;'#10;
  Result := Result + ''#10;
  Result := Result + GLSL_COMMON;
  Result := Result + ''#10;
  Result := Result + '// Paints one material into the current cell value, following the 2D SetCell'#10;
  Result := Result + '// rules: the eraser removes everything, "air" only clears dynamic cells,'#10;
  Result := Result + '// and regular materials only paint over empty/dynamic cells (solids resist).'#10;
  Result := Result + 'void applyPaint(uint mat, uint flags, uint rndSeed, inout uint cur) {'#10;
  Result := Result + '  if (mat == MAT_ERASER) {'#10;
  Result := Result + '    cur = packVox(MAT_EMPTY, 0u, 0u, 0u, 0u);'#10;
  Result := Result + '    return;'#10;
  Result := Result + '  }'#10;
  Result := Result + '  if (mat == MAT_EMPTY) {'#10;
  Result := Result + '    if (!isSolidMat(voxMat(cur))) cur = packVox(MAT_EMPTY, 0u, 0u, 0u, 0u);'#10;
  Result := Result + '    return;'#10;
  Result := Result + '  }'#10;
  Result := Result + '  uint curMat = voxMat(cur);'#10;
  Result := Result + '  if (curMat == mat && mat != MAT_FIRE) return;   // no repaint (fire refreshes)'#10;
  Result := Result + '  if (isSolidMat(curMat) && curMat != mat) return; // solids resist painting'#10;
  Result := Result + '  bool scattered = (flags & 1u) != 0u;'#10;
  Result := Result + '  if (scattered && rnd01(rndSeed) > 0.55) return;  // airbrush-style spray'#10;
  Result := Result + '  cur = makeVox(mat, rndSeed >> 8);'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'void main() {'#10;
  Result := Result + '  ivec3 p = ivec3(gl_GlobalInvocationID);'#10;
  Result := Result + '  if (!inBounds(p)) return;'#10;
  Result := Result + '  uint idx = voxIndex(p);'#10;
  Result := Result + '  uint cur = vx[idx];'#10;
  Result := Result + '  for (int c = 0; c < uCmdCount; c++) {'#10;
  Result := Result + '    uint base = uint(c) * 8u;'#10;
  Result := Result + '    uint ctype = cmdBuf[base];'#10;
  Result := Result + '    if (ctype == 1u) {'#10;
  Result := Result + '      // sphere brush'#10;
  Result := Result + '      ivec3 ctr = ivec3(int(cmdBuf[base + 1u]), int(cmdBuf[base + 2u]), int(cmdBuf[base + 3u]));'#10;
  Result := Result + '      float r = float(cmdBuf[base + 4u]) * 0.25;'#10;
  Result := Result + '      if (distance(vec3(p) + 0.5, vec3(ctr)) <= r)'#10;
  Result := Result + '        applyPaint(cmdBuf[base + 7u], cmdBuf[base + 5u], pcgHash(idx + 61u * pcgHash(uFrame)), cur);'#10;
  Result := Result + '    } else if (ctype == 2u) {'#10;
  Result := Result + '      // clear the whole box'#10;
  Result := Result + '      cur = packVox(MAT_EMPTY, 0u, 0u, 0u, 0u);'#10;
  Result := Result + '    } else if (ctype == 3u) {'#10;
  Result := Result + '      // axis-aligned box fill'#10;
  Result := Result + '      if (p.x >= int(cmdBuf[base + 1u]) && p.x <= int(cmdBuf[base + 2u]) &&'#10;
  Result := Result + '          p.y >= int(cmdBuf[base + 3u]) && p.y <= int(cmdBuf[base + 4u]) &&'#10;
  Result := Result + '          p.z >= int(cmdBuf[base + 5u]) && p.z <= int(cmdBuf[base + 6u]))'#10;
  Result := Result + '        applyPaint(cmdBuf[base + 7u], 0u, pcgHash(idx + 61u * pcgHash(uFrame)), cur);'#10;
  Result := Result + '    } else if (ctype == 4u) {'#10;
  Result := Result + '      // hollow cylinder shell around the Y axis'#10;
  Result := Result + '      vec2 xz = vec2(float(p.x), float(p.z)) + 0.5'#10;
  Result := Result + '               - vec2(float(cmdBuf[base + 1u]), float(cmdBuf[base + 2u]));'#10;
  Result := Result + '      float rad = length(xz);'#10;
  Result := Result + '      float outerR = float(cmdBuf[base + 5u]) * 0.25;'#10;
  Result := Result + '      float innerR = float(cmdBuf[base + 6u]) * 0.25;'#10;
  Result := Result + '      if (p.y >= int(cmdBuf[base + 3u]) && p.y <= int(cmdBuf[base + 4u]) &&'#10;
  Result := Result + '          rad <= outerR && rad >= innerR)'#10;
  Result := Result + '        applyPaint(cmdBuf[base + 7u], 0u, pcgHash(idx + 61u * pcgHash(uFrame)), cur);'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + '  vx[idx] = cur;'#10;
  Result := Result + '}'#10;
end;

{------------------------------------------------------------------------------
  SRC_DETONATE: 3D explosion pass.

  Blast queue layout (uint SSBO): [0] = count, then voxelIdx, radius*4, force
  triples starting at element 1. Two queues ping-pong: the read queue was
  filled last frame, the write queue is filled now and read next frame.
------------------------------------------------------------------------------}
function SRC_DETONATE: AnsiString;
begin
  Result := '';
  Result := Result + '#version 430'#10;
  Result := Result + 'layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;'#10;
  Result := Result + 'layout(std430, binding = 0) buffer Voxels { uint vx[]; };'#10;
  Result := Result + 'layout(std430, binding = 5) readonly buffer BlastRead { uint blastR[]; };'#10;
  Result := Result + 'layout(std430, binding = 6) buffer BlastWrite { uint blastW[]; };'#10;
  Result := Result + 'uniform uint uFrame;'#10;
  Result := Result + ''#10;
  Result := Result + GLSL_COMMON;
  Result := Result + ''#10;
  Result := Result + 'const uint BLAST_MAX = 16u;'#10;
  Result := Result + ''#10;
  Result := Result + '// Appends a 3D spherical blast (center voxel, radius*4, force) for next frame.'#10;
  Result := Result + 'void queueBlast(uint idx, uint radius4, uint force) {'#10;
  Result := Result + '  uint slot = atomicAdd(blastW[0], 1u);'#10;
  Result := Result + '  if (slot < BLAST_MAX - 1u) {'#10;
  Result := Result + '    uint b = 1u + slot * 3u;'#10;
  Result := Result + '    blastW[b] = idx;'#10;
  Result := Result + '    blastW[b + 1u] = radius4;'#10;
  Result := Result + '    blastW[b + 2u] = force;'#10;
  Result := Result + '  }'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'void main() {'#10;
  Result := Result + '  ivec3 p = ivec3(gl_GlobalInvocationID);'#10;
  Result := Result + '  if (!inBounds(p)) return;'#10;
  Result := Result + '  uint idx = voxIndex(p);'#10;
  Result := Result + '  uint cur = vx[idx];'#10;
  Result := Result + '  uint mat = voxMat(cur);'#10;
  Result := Result + '  bool queued = false;'#10;
  Result := Result + '  uint rndSeed = pcgHash(idx ^ (uFrame * 7919u + 17u));'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- 1. Apply the queued blasts to this very cell ----------------------'#10;
  Result := Result + '  // Every voxel checks every queued sphere and damages / ignites / knocks'#10;
  Result := Result + '  // back only ITSELF, so no write conflicts can occur.'#10;
  Result := Result + '  uint cnt = min(blastR[0], BLAST_MAX - 1u);'#10;
  Result := Result + '  for (uint k = 0u; k < cnt; k++) {'#10;
  Result := Result + '    uint b = 1u + k * 3u;'#10;
  Result := Result + '    ivec3 c = voxCoord(blastR[b]);'#10;
  Result := Result + '    float dist = distance(vec3(p) + 0.5, vec3(c) + 0.5);'#10;
  Result := Result + '    float rad = float(blastR[b + 1u]) * 0.25;'#10;
  Result := Result + '    int force = int(blastR[b + 2u]);'#10;
  Result := Result + '    if (dist > rad) continue;'#10;
  Result := Result + '    // Power falls off linearly towards the rim (2D formula)'#10;
  Result := Result + '    int power = int(float(force) - dist * float(force) / (rad + 1.0));'#10;
  Result := Result + '    if (power <= 0) continue;'#10;
  Result := Result + '    // Explosives chain-detonate instead of burning'#10;
  Result := Result + '    if (mat == MAT_NITRO || mat == MAT_POWDER) {'#10;
  Result := Result + '      if (!queued) {'#10;
  Result := Result + '        queueBlast(idx, mat == MAT_NITRO ? 20u : 12u, mat == MAT_NITRO ? 15u : 8u);'#10;
  Result := Result + '        queued = true;'#10;
  Result := Result + '      }'#10;
  Result := Result + '      continue;'#10;
  Result := Result + '    }'#10;
  Result := Result + '    // The blast centre turns into fire (2D: SetCell(X, Y, mtFire)); solids resist.'#10;
  Result := Result + '    // Glitch NEVER turns into fire - corruption must not feed flames.'#10;
  Result := Result + '    if (dist < 1.0 && !isSolidMat(mat) && mat != MAT_GLITCH) {'#10;
  Result := Result + '      cur = makeVox(MAT_FIRE, rndSeed);'#10;
  Result := Result + '      mat = MAT_FIRE;'#10;
  Result := Result + '      continue;'#10;
  Result := Result + '    }'#10;
  Result := Result + '    // Flammables caught in the blast catch fire'#10;
  Result := Result + '    if (flammableOf(mat) > 0u) {'#10;
  Result := Result + '      cur = makeVox(MAT_FIRE, rndSeed);'#10;
  Result := Result + '      mat = MAT_FIRE;'#10;
  Result := Result + '      continue;'#10;
  Result := Result + '    }'#10;
  Result := Result + '    // Solids take integrity damage and burst once their HP is gone'#10;
  Result := Result + '    if (isSolidMat(mat)) {'#10;
  Result := Result + '      int integ = int(voxInteg(cur)) - power;'#10;
  Result := Result + '      if (integ <= 0) {'#10;
  Result := Result + '        cur = packVox(MAT_EMPTY, 0u, 0u, 0u, 0u);'#10;
  Result := Result + '        mat = MAT_EMPTY;'#10;
  Result := Result + '      } else {'#10;
  Result := Result + '        cur = setVoxInteg(cur, uint(integ));'#10;
  Result := Result + '      }'#10;
  Result := Result + '      continue;'#10;
  Result := Result + '    }'#10;
  Result := Result + '    // Liquids / powders / gases get knockback velocity -> 3D crater debris'#10;
  Result := Result + '    if (isDynMat(mat)) {'#10;
  Result := Result + '      uint nv = uint(max(int(voxVel(cur)), power));'#10;
  Result := Result + '      cur = setVoxVel(cur, min(nv, 127u));'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- 2. Detect fresh detonations ----------------------------------------'#10;
  Result := Result + '  if (!queued) {'#10;
  Result := Result + '    if (mat == MAT_NITRO || mat == MAT_POWDER) {'#10;
  Result := Result + '      bool hot = voxVel(cur) > 0u; // already knocked back by a blast'#10;
  Result := Result + '      for (int k = 0; k < 6; k++) {'#10;
  Result := Result + '        ivec3 q = p + NEIGH6[k];'#10;
  Result := Result + '        if (!inBounds(q)) continue;'#10;
  Result := Result + '        uint nm = voxMat(vx[voxIndex(q)]);'#10;
  Result := Result + '        if (nm == MAT_FIRE || nm == MAT_LAVA) hot = true;'#10;
  Result := Result + '      }'#10;
  Result := Result + '      if (hot)'#10;
  Result := Result + '        queueBlast(idx, mat == MAT_NITRO ? 20u : 12u, mat == MAT_NITRO ? 15u : 8u);'#10;
  Result := Result + '    } else if (mat == MAT_LAVA) {'#10;
  Result := Result + '      // Lava under a solid cap builds pressure and erupts (volcano)'#10;
  Result := Result + '      ivec3 up = p + ivec3(0, 1, 0);'#10;
  Result := Result + '      if (inBounds(up) && isSolidMat(voxMat(vx[voxIndex(up)])) && rnd01(rndSeed) > 0.985)'#10;
  Result := Result + '        queueBlast(idx, 8u, 6u);'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  vx[idx] = cur;'#10;
  Result := Result + '}'#10;
end;

{------------------------------------------------------------------------------
  SRC_PLAN: movement intents + atomic destination claims.

  Every dynamic voxel picks exactly one target in its 27-neighbourhood
  (the 2D falling-sand rules lifted into 3D) and claims it with an
  atomicCompSwap on the claim SSBO. PHYSICS validates the claims afterwards,
  so a lost claim simply means "stay put this frame". Static solids and air
  never move.
------------------------------------------------------------------------------}
function SRC_PLAN: AnsiString;
begin
  Result := '';
  Result := Result + '#version 430'#10;
  Result := Result + 'layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;'#10;
  Result := Result + 'layout(std430, binding = 0) readonly buffer Voxels { uint vx[]; };'#10;
  Result := Result + 'layout(std430, binding = 2) writeonly buffer Plans { uint pl[]; };'#10;
  Result := Result + 'layout(std430, binding = 3) buffer Claims { uint cl[]; };'#10;
  Result := Result + 'uniform uint uFrame;'#10;
  Result := Result + ''#10;
  Result := Result + GLSL_COMMON;
  Result := Result + ''#10;
  Result := Result + '// The 8 horizontal directions, 8 diagonal-down and 8 diagonal-up directions,'#10;
  Result := Result + '// plus the 4 horizontal cardinal / diagonal directions.'#10;
  Result := Result + 'const ivec3 HORIZ8[8] = ivec3[8]('#10;
  Result := Result + '  ivec3(1, 0, 0), ivec3(-1, 0, 0), ivec3(0, 0, 1), ivec3(0, 0, -1),'#10;
  Result := Result + '  ivec3(1, 0, 1), ivec3(-1, 0, -1), ivec3(1, 0, -1), ivec3(-1, 0, 1));'#10;
  Result := Result + 'const ivec3 DIAG8[8] = ivec3[8]('#10;
  Result := Result + '  ivec3(1, -1, 0), ivec3(-1, -1, 0), ivec3(0, -1, 1), ivec3(0, -1, -1),'#10;
  Result := Result + '  ivec3(1, -1, 1), ivec3(-1, -1, -1), ivec3(1, -1, -1), ivec3(-1, -1, 1));'#10;
  Result := Result + 'const ivec3 UPDIAG8[8] = ivec3[8]('#10;
  Result := Result + '  ivec3(1, 1, 0), ivec3(-1, 1, 0), ivec3(0, 1, 1), ivec3(0, 1, -1),'#10;
  Result := Result + '  ivec3(1, 1, 1), ivec3(-1, 1, -1), ivec3(1, 1, -1), ivec3(-1, 1, 1));'#10;
  Result := Result + 'const ivec3 CARD4[4] = ivec3[4]('#10;
  Result := Result + '  ivec3(1, 0, 0), ivec3(-1, 0, 0), ivec3(0, 0, 1), ivec3(0, 0, -1));'#10;
  Result := Result + 'const ivec3 HDIAG4[4] = ivec3[4]('#10;
  Result := Result + '  ivec3(1, 0, 1), ivec3(-1, 0, -1), ivec3(1, 0, -1), ivec3(-1, 0, 1));'#10;
  Result := Result + ''#10;
  Result := Result + '// Tries to enter cell t from p. Entry rules: empty target = plain move;'#10;
  Result := Result + '// dynamic target with lower density when falling (or higher density when'#10;
  Result := Result + '// rising) = density swap. On success the destination is claimed atomically'#10;
  Result := Result + '// and the plan is written.'#10;
  Result := Result + 'bool tryEnter(uint idx, ivec3 p, uint myMat, ivec3 t, bool rising, bool allowSwap, inout uint plan) {'#10;
  Result := Result + '  if (!inBounds(t)) return false;'#10;
  Result := Result + '  uint tm = voxMat(vx[voxIndex(t)]);'#10;
  Result := Result + '  bool swap = false;'#10;
  Result := Result + '  if (tm == MAT_EMPTY) {'#10;
  Result := Result + '    swap = false;'#10;
  Result := Result + '  } else if (allowSwap && isDynMat(tm)) {'#10;
  Result := Result + '    if (rising) swap = densityOf(tm) > densityOf(myMat);'#10;
  Result := Result + '    else swap = densityOf(tm) < densityOf(myMat);'#10;
  Result := Result + '    if (!swap) return false;'#10;
  Result := Result + '  } else {'#10;
  Result := Result + '    return false;'#10;
  Result := Result + '  }'#10;
  Result := Result + '  uint claimVal = (idx << 1) | (swap ? 1u : 0u);'#10;
  Result := Result + '  if (atomicCompSwap(cl[voxIndex(t)], CLAIM_NONE, claimVal) != CLAIM_NONE) return false;'#10;
  Result := Result + '  plan = dirCode(t - p) | (swap ? 32u : 0u);'#10;
  Result := Result + '  return true;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Structural integrity: a wall/wood voxel whose integrity was blasted to'#10;
  Result := Result + '// 0 is rubble - it collapses like loose sand (falls straight down, slides'#10;
  Result := Result + '// on the 8 down-diagonals) until it comes to rest. The reaction pass can'#10;
  Result := Result + '// restore integrity once it is supported again (statics propagation).'#10;
  Result := Result + 'bool isRubbleMat(uint m, uint v) {'#10;
  Result := Result + '  return (m == MAT_WALL || m == MAT_WOOD) && voxInteg(v) == 0u;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'void main() {'#10;
  Result := Result + '  ivec3 p = ivec3(gl_GlobalInvocationID);'#10;
  Result := Result + '  if (!inBounds(p)) return;'#10;
  Result := Result + '  uint idx = voxIndex(p);'#10;
  Result := Result + '  uint plan = DIR_STAY;'#10;
  Result := Result + '  uint cur = vx[idx];'#10;
  Result := Result + '  uint mat = voxMat(cur);'#10;
  Result := Result + ''#10;
  Result := Result + '  // Air and static solids never move. Rubble (blasted wall/wood with zero'#10;
  Result := Result + '  // integrity) DOES move: it collapses along the powder rules.'#10;
  Result := Result + '  if (mat != MAT_EMPTY && (!isSolidMat(mat) || isRubbleMat(mat, cur))) {'#10;
  Result := Result + '    // Coherent rotation seed: shared by the whole 4x4x4 cell column of'#10;
  Result := Result + '    // this frame so neighbouring voxels try the SAME direction first -'#10;
  Result := Result + '    // the flow becomes one calm stream instead of individual flicker.'#10;
  Result := Result + '    uint rnd = pcgHash((idx >> 5) ^ (uFrame * 747796405u + 1u));'#10;
  Result := Result + '    bool done = false;'#10;
  Result := Result + ''#10;
  Result := Result + '    if (voxVel(cur) > 0u) {'#10;
  Result := Result + '      // ---- Knockback flight (explosion debris): fly sideways / upwards ----'#10;
  Result := Result + '      ivec3 h = HORIZ8[int(rnd & 7u)];'#10;
  Result := Result + '      done = tryEnter(idx, p, mat, p + ivec3(h.x, 1, h.z), false, false, plan);'#10;
  Result := Result + '      if (!done)'#10;
  Result := Result + '        done = tryEnter(idx, p, mat, p + ivec3(h.x, 0, h.z), false, false, plan);'#10;
  Result := Result + '      if (!done)'#10;
  Result := Result + '        done = tryEnter(idx, p, mat, p + ivec3(0, 1, 0), false, false, plan);'#10;
  Result := Result + '    } else if (isPowderMat(mat) || isRubbleMat(mat, cur)) {'#10;
  Result := Result + '      // ---- Powders + collapsed rubble: straight down, then diagonals ----'#10;
  Result := Result + '      // (the diagonals are what piles up real 3D sand cones)'#10;
  Result := Result + '      // Sand friction: 55% chance to stay put on a diagonal at all,'#10;
  Result := Result + '      // which flattens piles into calm slopes (rubble always slides).'#10;
  Result := Result + '      bool friction = (mat == MAT_SAND) && (rnd01(rnd ^ 0xA5A5u) < 0.45);'#10;
  Result := Result + '      done = tryEnter(idx, p, mat, p + ivec3(0, -1, 0), false, true, plan);'#10;
  Result := Result + '      if (!done && !friction) {'#10;
  Result := Result + '        int rot = int(rnd & 7u);'#10;
  Result := Result + '        for (int k = 0; k < 8 && !done; k++)'#10;
  Result := Result + '          done = tryEnter(idx, p, mat, p + DIAG8[(k + rot) & 7], false, true, plan);'#10;
  Result := Result + '      }'#10;
  Result := Result + '    } else if (isLiquidMat(mat)) {'#10;
  Result := Result + '      // ---- Liquids: down, 4 cardinals, 4 diagonals, then down-diagonals ----'#10;
  Result := Result + '      // Horizontal surface spread is damped when the voxel has found its'#10;
  Result := Result + '      // level (no free cell straight below): pools settle calmly and the'#10;
  Result := Result + '      // waterfall keeps a straight column instead of shivering.'#10;
  Result := Result + '      done = tryEnter(idx, p, mat, p + ivec3(0, -1, 0), false, true, plan);'#10;
  Result := Result + '      bool settled = !done;'#10;
  Result := Result + '      if (settled) {'#10;
  Result := Result + '        ivec3 bp = p + ivec3(0, -1, 0);'#10;
  Result := Result + '        uint below = inBounds(bp) ? voxMat(vx[voxIndex(bp)]) : MAT_WALL;'#10;
  Result := Result + '        settled = below != MAT_EMPTY && !isLiquidMat(below);'#10;
  Result := Result + '      }'#10;
  Result := Result + '      if (!done && !(settled && (rnd01(rnd ^ 0x33u) < 0.55))) {'#10;
  Result := Result + '        int rot = int(rnd & 3u);'#10;
  Result := Result + '        for (int k = 0; k < 4 && !done; k++)'#10;
  Result := Result + '          done = tryEnter(idx, p, mat, p + CARD4[(k + rot) & 3], false, true, plan);'#10;
  Result := Result + '        for (int k = 0; k < 4 && !done; k++)'#10;
  Result := Result + '          done = tryEnter(idx, p, mat, p + HDIAG4[(k + rot) & 3], false, true, plan);'#10;
  Result := Result + '        if (!done) {'#10;
  Result := Result + '          int rot8 = int(rnd & 7u);'#10;
  Result := Result + '          for (int k = 0; k < 8 && !done; k++)'#10;
  Result := Result + '            done = tryEnter(idx, p, mat, p + DIAG8[(k + rot8) & 7], false, true, plan);'#10;
  Result := Result + '        }'#10;
  Result := Result + '      }'#10;
  Result := Result + '    } else {'#10;
  Result := Result + '      // ---- Gases: entropy drift, up (through heavier fluids), sideways ----'#10;
  Result := Result + '      if (rnd01(rnd) < 0.12) {'#10;
  Result := Result + '        ivec3 h = HORIZ8[int((rnd >> 8) & 7u)];'#10;
  Result := Result + '        done = tryEnter(idx, p, mat, p + h, false, false, plan);'#10;
  Result := Result + '      }'#10;
  Result := Result + '      if (!done) {'#10;
  Result := Result + '        // rising swap: a heavier liquid/gas above gets displaced downwards'#10;
  Result := Result + '        done = tryEnter(idx, p, mat, p + ivec3(0, 1, 0), true, true, plan);'#10;
  Result := Result + '        if (!done) {'#10;
  Result := Result + '          int rot = int(rnd & 3u);'#10;
  Result := Result + '          for (int k = 0; k < 4 && !done; k++)'#10;
  Result := Result + '            done = tryEnter(idx, p, mat, p + CARD4[(k + rot) & 3], false, false, plan);'#10;
  Result := Result + '          if (!done) {'#10;
  Result := Result + '            int rot8 = int(rnd & 7u);'#10;
  Result := Result + '            for (int k = 0; k < 8 && !done; k++)'#10;
  Result := Result + '              done = tryEnter(idx, p, mat, p + UPDIAG8[(k + rot8) & 7], false, false, plan);'#10;
  Result := Result + '          }'#10;
  Result := Result + '        }'#10;
  Result := Result + '      }'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  pl[idx] = plan;'#10;
  Result := Result + '}'#10;
end;

{------------------------------------------------------------------------------
  SRC_PHYSICS: resolves the claims into the NEXT grid (ping-pong SSBO) and
  applies all cellular-automata reactions, expressed RECEIVER-SIDE (every
  voxel only ever writes its own next state, which keeps the pass race-free
  without atomics).

  Consistency protocol (identical predicate on both endpoints):
    Arrival  at i: cl[i] = m  AND (cl[m] free OR mutual swap pair)
    Departure of i: cl[t(i)] = i AND cl[i] free
  The mutual-swap case (a falling powder and a rising gas claiming each
  other) executes the exchange directly; without it such pairs would block
  each other forever.
------------------------------------------------------------------------------}
function SRC_PHYSICS: AnsiString;
begin
  Result := '';
  Result := Result + '#version 430'#10;
  Result := Result + 'layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;'#10;
  Result := Result + 'layout(std430, binding = 0) readonly buffer VoxelsA { uint va[]; }; // current grid'#10;
  Result := Result + 'layout(std430, binding = 1) writeonly buffer VoxelsB { uint vb[]; }; // next grid'#10;
  Result := Result + 'layout(std430, binding = 2) readonly buffer Plans { uint pl[]; };'#10;
  Result := Result + 'layout(std430, binding = 3) readonly buffer Claims { uint cl[]; };'#10;
  Result := Result + 'uniform uint uFrame;'#10;
  Result := Result + ''#10;
  Result := Result + GLSL_COMMON;
  Result := Result + ''#10;
  Result := Result + '// Outside the grid the 2D reference returns an unbreakable wall.'#10;
  Result := Result + 'uint matAt(ivec3 q) {'#10;
  Result := Result + '  if (!inBounds(q)) return MAT_WALL;'#10;
  Result := Result + '  return voxMat(va[voxIndex(q)]);'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'bool anyNeighborIs(ivec3 p, uint mat) {'#10;
  Result := Result + '  for (int k = 0; k < 6; k++)'#10;
  Result := Result + '    if (matAt(p + NEIGH6[k]) == mat) return true;'#10;
  Result := Result + '  return false;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// The 4 horizontal cardinal directions (load-bearing statics check).'#10;
  Result := Result + 'const ivec3 CARD4_STATIC[4] = ivec3[4]('#10;
  Result := Result + '  ivec3(1, 0, 0), ivec3(-1, 0, 0), ivec3(0, 0, 1), ivec3(0, 0, -1));'#10;
  Result := Result + ''#10;
  Result := Result + '// Receiver-side reaction table. Mirrors ProcessReactions() of the 2D version:'#10;
  Result := Result + '// every rule transforms the cell ITSELF based on its 6 neighbours.'#10;
  Result := Result + 'uint applyReactions(ivec3 p, uint idx, uint cur) {'#10;
  Result := Result + '  uint mat = voxMat(cur);'#10;
  Result := Result + '  uint rnd = pcgHash(idx ^ (uFrame * 2891336453u + 3u));'#10;
  Result := Result + '  uint empty = packVox(MAT_EMPTY, 0u, 0u, 0u, 0u);'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- gases die at the ceiling (no pile-up under the top face) ----------'#10;
  Result := Result + '  if (p.y == GRID_Y - 1 && (mat == MAT_FIRE || mat == MAT_STEAM))'#10;
  Result := Result + '    return empty;'#10;
  Result := Result + ''#10;
  Result := Result + '  // Knockback velocity decays while the debris is blocked.'#10;
  Result := Result + '  if (voxVel(cur) > 0u) cur = setVoxVel(cur, voxVel(cur) - 1u);'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- air: things can grow into empty space ------------------------------'#10;
  Result := Result + '  if (mat == MAT_EMPTY) {'#10;
  Result := Result + '    for (int k = 0; k < 6; k++) {'#10;
  Result := Result + '      ivec3 q = p + NEIGH6[k];'#10;
  Result := Result + '      if (!inBounds(q)) continue;'#10;
  Result := Result + '      uint qv = va[voxIndex(q)];'#10;
  Result := Result + '      uint qm = voxMat(qv);'#10;
  Result := Result + '      if (qm == MAT_GLITCH) {'#10;
  Result := Result + '        // glitch corruption spreads slowly through 3D space (and the'#10;
  Result := Result + '        // source itself decays, so corruption stays a local event)'#10;
  Result := Result + '        if (rnd01(rnd ^ uint(k)) < 0.015) return makeVox(MAT_GLITCH, rnd);'#10;
  Result := Result + '      } else if (qm == MAT_TAP) {'#10;
  Result := Result + '        // a learned tap clones its remembered material into the neighbourhood'#10;
  Result := Result + '        uint sp = voxSpawn(qv);'#10;
  Result := Result + '        if (sp != MAT_TAP && sp != MAT_EMPTY && rnd01(rnd ^ uint(k)) < 0.4)'#10;
  Result := Result + '          return makeVox(sp, rnd);'#10;
  Result := Result + '      }'#10;
  Result := Result + '    }'#10;
  Result := Result + '    // plants grow straight up into air (a plant sits directly below);'#10;
  Result := Result + '    // height caps keep growth inside the greenhouse (2 free voxels)'#10;
  Result := Result + '    // and near the ground level (plants only below y = 24)'#10;
  Result := Result + '    if (p.y < 24u && matAt(p + ivec3(0, -1, 0)) == MAT_PLANT && rnd01(rnd) < 0.02)'#10;
  Result := Result + '      return makeVox(MAT_PLANT, rnd);'#10;
  Result := Result + '    return empty;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- wall / wood statics: supported voxels heal, overhangs collapse ---'#10;
  Result := Result + '  if (mat == MAT_WALL || mat == MAT_WOOD) {'#10;
  Result := Result + '    // Support = ground row OR a load-bearing neighbour (wall/wood that is'#10;
  Result := Result + '    // not rubble itself) in any of the 4 horizontal cardinal slots.'#10;
  Result := Result + '    bool supported = (p.y == 0);'#10;
  Result := Result + '    if (!supported) {'#10;
  Result := Result + '      for (int k = 0; k < 4; k++) {'#10;
  Result := Result + '        ivec3 q = p + CARD4_STATIC[k];'#10;
  Result := Result + '        if (inBounds(q)) {'#10;
  Result := Result + '          uint qv = va[voxIndex(q)];'#10;
  Result := Result + '          uint qm = voxMat(qv);'#10;
  Result := Result + '          if ((qm == MAT_WALL || qm == MAT_WOOD) && voxInteg(qv) > 0u)'#10;
  Result := Result + '            { supported = true; break; }'#10;
  Result := Result + '        }'#10;
  Result := Result + '      }'#10;
  Result := Result + '    }'#10;
  Result := Result + '    if (supported) {'#10;
  Result := Result + '      // heal 1 HP per frame back to the material maximum (2D behaviour:'#10;
  Result := Result + '      // a damaged but braced structure becomes solid again)'#10;
  Result := Result + '      uint maxI = integrityOf(mat);'#10;
  Result := Result + '      if (voxInteg(cur) < maxI) return setVoxInteg(cur, voxInteg(cur) + 1u);'#10;
  Result := Result + '    } else {'#10;
  Result := Result + '      // hanging: integrity drains, and at zero the PLAN pass lets the'#10;
  Result := Result + '      // voxel rain down as rubble (chain reaction from the cut made by'#10;
  Result := Result + '      // the acid / blast - the overhang crumbles layer by layer)'#10;
  Result := Result + '      if (voxInteg(cur) > 0u) return setVoxInteg(cur, voxInteg(cur) - 1u);'#10;
  Result := Result + '    }'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- victims of acid dissolve (receiver side of "acid eats matter") -----'#10;
  Result := Result + '  if (mat == MAT_SAND || mat == MAT_WOOD || mat == MAT_WALL || mat == MAT_PLANT ||'#10;
  Result := Result + '      mat == MAT_ICE || mat == MAT_SALT || mat == MAT_POWDER || mat == MAT_NITRO) {'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_ACID) && rnd01(rnd) < 0.5) return empty;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- fire: burns out, needs oxygen --------------------------------------'#10;
  Result := Result + '  if (mat == MAT_FIRE) {'#10;
  Result := Result + '    uint life = voxLife(cur);'#10;
  Result := Result + '    bool oxygen = false;'#10;
  Result := Result + '    for (int k = 0; k < 6; k++)'#10;
  Result := Result + '      if (matAt(p + NEIGH6[k]) == MAT_EMPTY) { oxygen = true; break; }'#10;
  Result := Result + '    // starved fire burns out 4x faster (fresh air 1 HP, smothered -4 HP)'#10;
  Result := Result + '    life = oxygen ? life - 1u : (life > 4u ? life - 4u : 0u);'#10;
  Result := Result + '    if (life == 0u) return empty;'#10;
  Result := Result + '    return setVoxLife(cur, life);'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- steam dissipates ----------------------------------------------------'#10;
  Result := Result + '  if (mat == MAT_STEAM) {'#10;
  Result := Result + '    uint life = voxLife(cur);'#10;
  Result := Result + '    if (life <= 1u) return empty;'#10;
  Result := Result + '    return setVoxLife(cur, life - 1u);'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- water ---------------------------------------------------------------'#10;
  Result := Result + '  if (mat == MAT_WATER) {'#10;
  Result := Result + '    // fire flashes water to steam; lava evaporates it (lava side turns stone)'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_FIRE)) return makeVox(MAT_STEAM, rnd);'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_LAVA) && rnd01(rnd) < 0.9) return makeVox(MAT_STEAM, rnd);'#10;
  Result := Result + '    // plants absorb adjacent water'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_PLANT) && rnd01(rnd) < 0.01) return makeVox(MAT_PLANT, rnd);'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- ice -----------------------------------------------------------------'#10;
  Result := Result + '  if (mat == MAT_ICE) {'#10;
  Result := Result + '    // lava directly above flashes ice to steam, sideways contact melts it'#10;
  Result := Result + '    if (matAt(p + ivec3(0, 1, 0)) == MAT_LAVA) return makeVox(MAT_STEAM, rnd);'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_FIRE) || anyNeighborIs(p, MAT_LAVA)) return makeVox(MAT_WATER, rnd);'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_WATER) && rnd01(rnd) < 0.01) return makeVox(MAT_WATER, rnd);'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- salt ----------------------------------------------------------------'#10;
  Result := Result + '  if (mat == MAT_SALT) {'#10;
  Result := Result + '    // salt dissolves in water'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_WATER)) return empty;'#10;
  Result := Result + '    // lava slowly melts salt into more lava'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_LAVA) && rnd01(rnd) < 0.3) return makeVox(MAT_LAVA, rnd);'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- acid ----------------------------------------------------------------'#10;
  Result := Result + '  if (mat == MAT_ACID) {'#10;
  Result := Result + '    // Acid consumes itself while eating (the victims dissolve on their side).'#10;
  Result := Result + '    bool food = anyNeighborIs(p, MAT_SAND) || anyNeighborIs(p, MAT_WOOD) ||'#10;
  Result := Result + '                anyNeighborIs(p, MAT_WALL) || anyNeighborIs(p, MAT_PLANT) ||'#10;
  Result := Result + '                anyNeighborIs(p, MAT_ICE) || anyNeighborIs(p, MAT_SALT) ||'#10;
  Result := Result + '                anyNeighborIs(p, MAT_POWDER) || anyNeighborIs(p, MAT_NITRO);'#10;
  Result := Result + '    if (food && rnd01(rnd) < 0.6) return empty;'#10;
  Result := Result + '    // water neutralizes acid'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_WATER) && rnd01(rnd) < 0.2) return empty;'#10;
  Result := Result + '    // lava boils acid away (acid side of the lava reaction)'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_LAVA) && rnd01(rnd) < 0.5) return makeVox(MAT_STEAM, rnd);'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- lava ----------------------------------------------------------------'#10;
  Result := Result + '  if (mat == MAT_LAVA) {'#10;
  Result := Result + '    // Lava + Water -> Stone + Steam (the water side evaporates on its own)'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_WATER) && rnd01(rnd) < 0.6) return makeVox(MAT_WALL, rnd);'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- sand ----------------------------------------------------------------'#10;
  Result := Result + '  if (mat == MAT_SAND) {'#10;
  Result := Result + '    // lava slowly melts sand into lava (grows the lava puddle)'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_LAVA) && rnd01(rnd) < 0.25) return makeVox(MAT_LAVA, rnd);'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- flammables ignite (explosives detonate via the DETONATE pass) ------'#10;
  Result := Result + '  if (mat == MAT_WOOD || mat == MAT_OIL || mat == MAT_PLANT) {'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_FIRE))'#10;
  Result := Result + '      return packVox(MAT_FIRE, 14u + flammableOf(mat) * 3u + (rnd % 8u), 0u, 0u, 0u);'#10;
  Result := Result + '    if (anyNeighborIs(p, MAT_LAVA) && rnd01(rnd) < 0.25)'#10;
  Result := Result + '      return packVox(MAT_FIRE, 14u + flammableOf(mat) * 3u + (rnd % 8u), 0u, 0u, 0u);'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- tap: learn what to clone -------------------------------------------'#10;
  Result := Result + '  if (mat == MAT_TAP) {'#10;
  Result := Result + '    if (voxSpawn(cur) == MAT_TAP) {'#10;
  Result := Result + '      for (int k = 0; k < 6; k++) {'#10;
  Result := Result + '        ivec3 q = p + NEIGH6[k];'#10;
  Result := Result + '        if (!inBounds(q)) continue;'#10;
  Result := Result + '        uint qm = voxMat(va[voxIndex(q)]);'#10;
  Result := Result + '        if (qm != MAT_TAP && qm != MAT_EMPTY) return setVoxSpawn(cur, qm);'#10;
  Result := Result + '      }'#10;
  Result := Result + '    }'#10;
  Result := Result + '    return cur;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // --- glitch: self-decay on the receiver side ---------------------------'#10;
  Result := Result + '  // (0.5% per frame - corruption dies out instead of conquering the box)'#10;
  Result := Result + '  if (mat == MAT_GLITCH && rnd01(rnd ^ 0x1D7Eu) < 0.005) return empty;'#10;
  Result := Result + ''#10;
  Result := Result + '  // glitch flickers render-side; oil / wall / eraser have no further rules'#10;
  Result := Result + '  return cur;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'void main() {'#10;
  Result := Result + '  ivec3 p = ivec3(gl_GlobalInvocationID);'#10;
  Result := Result + '  if (!inBounds(p)) return;'#10;
  Result := Result + '  uint idx = voxIndex(p);'#10;
  Result := Result + '  uint cur = va[idx];'#10;
  Result := Result + '  uint mat = voxMat(cur);'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- A) Arrival: another voxel claimed this cell -----------------------'#10;
  Result := Result + '  uint claimOfMe = cl[idx];'#10;
  Result := Result + '  if (claimOfMe != CLAIM_NONE) {'#10;
  Result := Result + '    uint m = claimOfMe >> 1;'#10;
  Result := Result + '    uint claimOnM = cl[m];'#10;
  Result := Result + '    if (claimOnM == CLAIM_NONE || (claimOnM >> 1) == idx) {'#10;
  Result := Result + '      // Valid arrival (or mutual swap pair): adopt the mover content.'#10;
  Result := Result + '      uint content = va[m];'#10;
  Result := Result + '      uint cmat = voxMat(content);'#10;
  Result := Result + '      // gases decay while drifting and burn out completely: a fire that'#10;
  Result := Result + '      // keeps moving never passes through applyReactions, so without this'#10;
  Result := Result + '      // kill here a racing fire would glow at the ceiling forever.'#10;
  Result := Result + '      if (cmat == MAT_FIRE || cmat == MAT_STEAM) {'#10;
  Result := Result + '        uint lf = voxLife(content);'#10;
  Result := Result + '        if (lf <= 1u) { vb[idx] = packVox(MAT_EMPTY, 0u, 0u, 0u, 0u); return; }'#10;
  Result := Result + '        content = setVoxLife(content, lf - 1u);'#10;
  Result := Result + '      }'#10;
  Result := Result + '      if (voxVel(content) > 0u)'#10;
  Result := Result + '        content = setVoxVel(content, voxVel(content) - 1u);'#10;
  Result := Result + '      vb[idx] = content;'#10;
  Result := Result + '      return;'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- B) Departure: my own plan won -------------------------------------'#10;
  Result := Result + '  if (mat != MAT_EMPTY) {'#10;
  Result := Result + '    uint myplan = pl[idx];'#10;
  Result := Result + '    uint dir = myplan & 31u;'#10;
  Result := Result + '    if (dir != DIR_STAY) {'#10;
  Result := Result + '      ivec3 t = p + dirOffset(dir);'#10;
  Result := Result + '      if (inBounds(t)) {'#10;
  Result := Result + '        uint myClaim = (idx << 1) | ((myplan >> 5) & 1u);'#10;
  Result := Result + '        if (cl[voxIndex(t)] == myClaim && cl[idx] == CLAIM_NONE) {'#10;
  Result := Result + '          if (((myplan >> 5) & 1u) == 1u)'#10;
  Result := Result + '            vb[idx] = va[voxIndex(t)]; // swap: displaced content rises here'#10;
  Result := Result + '          else'#10;
  Result := Result + '            vb[idx] = packVox(MAT_EMPTY, 0u, 0u, 0u, 0u); // plain move: vacate'#10;
  Result := Result + '          return;'#10;
  Result := Result + '        }'#10;
  Result := Result + '      }'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- C) Stay: apply the receiver-side reaction table -------------------'#10;
  Result := Result + '  vb[idx] = applyReactions(p, idx, cur);'#10;
  Result := Result + '}'#10;
end;

{------------------------------------------------------------------------------
  SRC_RENDER: per-pixel 3D DDA voxel raymarcher with the CHAOS particle look.

  - Surface culling: the DDA stops at the first opaque voxel, hidden interior
    voxels are never shaded.
  - Translucency: liquids & gases are accumulated front-to-back with soft
    round splats, depth-dependent absorption and a glowing core.
  - Opaque voxels get directional light, cheap 6-neighbour ambient occlusion,
    rounded/beveled normals (soft round particle splats) and a rim glow that
    is especially intense for Lava / Fire / Acid / Glitch / Nitro.
  - A glowing glass box wireframe and the pulsing 3D cursor preview sphere
    are composited on top.
  - The invocation matching the mouse pixel writes the DDA pick result
    (mode / hit voxel / world hit / surface normal) into the pick SSBO.
------------------------------------------------------------------------------}
function SRC_RENDER: AnsiString;
begin
  Result := '';
  Result := Result + '#version 430'#10;
  Result := Result + 'layout(local_size_x = 16, local_size_y = 16) in;'#10;
  Result := Result + 'layout(rgba8, binding = 0) writeonly uniform image2D imgOut;'#10;
  Result := Result + 'layout(std430, binding = 0) readonly buffer Voxels { uint vx[]; };'#10;
  Result := Result + 'layout(std430, binding = 7) buffer Pick { float pick[]; };'#10;
  Result := Result + 'uniform vec2 uRes;'#10;
  Result := Result + 'uniform vec3 uCamPos;'#10;
  Result := Result + 'uniform vec3 uCamFwd;'#10;
  Result := Result + 'uniform vec3 uCamRight;'#10;
  Result := Result + 'uniform vec3 uCamUp;'#10;
  Result := Result + 'uniform vec2 uTanFov;'#10;
  Result := Result + 'uniform float uTime;'#10;
  Result := Result + 'uniform int uGroundY;'#10;
  Result := Result + 'uniform vec2 uMousePix;'#10;
  Result := Result + 'uniform int uPickActive;'#10;
  Result := Result + 'uniform vec3 uCursorPos;'#10;
  Result := Result + 'uniform float uCursorRadius;'#10;
  Result := Result + 'uniform int uCursorVisible;'#10;
  Result := Result + ''#10;
  Result := Result + GLSL_COMMON;
  Result := Result + ''#10;
  Result := Result + '// World-space box of the simulation (96:80:96 aspect preserved).'#10;
  Result := Result + 'const vec3 BOX_MIN = vec3(-0.60, -0.50, -0.60);'#10;
  Result := Result + 'const vec3 BOX_MAX = vec3(0.60, 0.50, 0.60);'#10;
  Result := Result + 'const vec3 VOX_SIZE = vec3(0.0125);'#10;
  Result := Result + ''#10;
  Result := Result + 'vec3 voxelCenter(ivec3 v) {'#10;
  Result := Result + '  return BOX_MIN + (vec3(v) + 0.5) * VOX_SIZE;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Compact hue -> RGB (for the flickering glitch corruption).'#10;
  Result := Result + 'vec3 hueRGB(float h) {'#10;
  Result := Result + '  return clamp(abs(mod(h * 6.0 + vec3(0.0, 4.0, 2.0), 6.0) - 3.0) - 1.0, 0.0, 1.0);'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'float voxelRnd(ivec3 v) {'#10;
  Result := Result + '  return rnd01(uint(v.x + 96 * v.y + 7680 * v.z));'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Base albedo per material (the 2D reference palette).'#10;
  Result := Result + 'vec3 matAlbedo(uint m, ivec3 v, uint cv) {'#10;
  Result := Result + '  if (m == MAT_SAND) return vec3(0.93, 0.84, 0.51);'#10;
  Result := Result + '  if (m == MAT_WATER) return vec3(0.22, 0.46, 1.00);'#10;
  Result := Result + '  if (m == MAT_WALL) return vec3(0.52, 0.52, 0.57);'#10;
  Result := Result + '  if (m == MAT_WOOD) return vec3(0.42, 0.24, 0.12);'#10;
  Result := Result + '  if (m == MAT_FIRE) {'#10;
  Result := Result + '    float life = float(voxLife(cv)) / 100.0;'#10;
  Result := Result + '    return mix(vec3(1.00, 0.28, 0.02), vec3(1.00, 0.85, 0.25), clamp(life, 0.0, 1.0));'#10;
  Result := Result + '  }'#10;
  Result := Result + '  if (m == MAT_POWDER) return vec3(0.38, 0.38, 0.40);'#10;
  Result := Result + '  if (m == MAT_NITRO) return vec3(0.10, 1.00, 0.45);'#10;
  Result := Result + '  if (m == MAT_GLITCH) return hueRGB(fract(uTime * 0.6 + voxelRnd(v)));'#10;
  Result := Result + '  if (m == MAT_TAP) return vec3(0.90, 0.96, 1.00);'#10;
  Result := Result + '  if (m == MAT_OIL) return vec3(0.16, 0.11, 0.05);'#10;
  Result := Result + '  if (m == MAT_LAVA) {'#10;
  Result := Result + '    float pulse = 0.85 + 0.15 * sin(uTime * 3.0 + float(v.y) * 0.7);'#10;
  Result := Result + '    return vec3(1.00, 0.30, 0.03) * pulse;'#10;
  Result := Result + '  }'#10;
  Result := Result + '  if (m == MAT_STEAM) return vec3(0.85, 0.88, 0.92);'#10;
  Result := Result + '  if (m == MAT_ACID) return vec3(0.72, 1.00, 0.06);'#10;
  Result := Result + '  if (m == MAT_SALT) return vec3(0.95, 0.98, 1.00);'#10;
  Result := Result + '  if (m == MAT_PLANT) return vec3(0.13, 0.62, 0.16);'#10;
  Result := Result + '  if (m == MAT_ICE) return vec3(0.62, 0.87, 1.00);'#10;
  Result := Result + '  return vec3(0.5);'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Translucency of liquids & gases (opaque materials return 1.0).'#10;
  Result := Result + 'float matAlpha(uint m) {'#10;
  Result := Result + '  if (m == MAT_WATER) return 0.34;'#10;
  Result := Result + '  if (m == MAT_ACID) return 0.42;'#10;
  Result := Result + '  if (m == MAT_OIL) return 0.50;'#10;
  Result := Result + '  if (m == MAT_LAVA) return 0.88;'#10;
  Result := Result + '  if (m == MAT_FIRE) return 0.55;'#10;
  Result := Result + '  if (m == MAT_STEAM) return 0.22;'#10;
  Result := Result + '  return 1.0;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Emissive glow (glowing core) of hot / toxic / corrupted materials.'#10;
  Result := Result + 'vec3 matEmissive(uint m, ivec3 v) {'#10;
  Result := Result + '  if (m == MAT_FIRE) return vec3(1.0, 0.45, 0.10) * 1.6;'#10;
  Result := Result + '  if (m == MAT_LAVA) return vec3(1.0, 0.32, 0.04) * 1.1;'#10;
  Result := Result + '  if (m == MAT_ACID) return vec3(0.70, 1.00, 0.05) * 0.45;'#10;
  Result := Result + '  if (m == MAT_NITRO) return vec3(0.15, 1.00, 0.50) * 0.5;'#10;
  Result := Result + '  if (m == MAT_GLITCH) return hueRGB(fract(uTime * 0.8 + voxelRnd(v) * 6.0)) * 0.9;'#10;
  Result := Result + '  if (m == MAT_STEAM) return vec3(0.55, 0.60, 0.66) * 0.06;'#10;
  Result := Result + '  return vec3(0.0);'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Rim-light strength per material (strong on the hot / corrupted ones).'#10;
  Result := Result + 'float matRimStrength(uint m) {'#10;
  Result := Result + '  if (m == MAT_FIRE) return 1.6;'#10;
  Result := Result + '  if (m == MAT_LAVA) return 1.3;'#10;
  Result := Result + '  if (m == MAT_ACID) return 1.1;'#10;
  Result := Result + '  if (m == MAT_NITRO) return 1.0;'#10;
  Result := Result + '  if (m == MAT_GLITCH) return 1.7;'#10;
  Result := Result + '  if (m == MAT_WATER) return 0.5;'#10;
  Result := Result + '  if (m == MAT_ICE) return 0.6;'#10;
  Result := Result + '  return 0.18;'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'vec3 matRimColor(uint m) {'#10;
  Result := Result + '  if (m == MAT_WATER || m == MAT_ICE) return vec3(0.45, 0.70, 1.00);'#10;
  Result := Result + '  if (m == MAT_GLITCH) return vec3(1.0, 0.30, 1.00);'#10;
  Result := Result + '  return vec3(1.00, 0.62, 0.25);'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + '// Distance between a ray and a line segment (glass box wireframe).'#10;
  Result := Result + 'float distRaySeg(vec3 ro, vec3 rd, vec3 a, vec3 b) {'#10;
  Result := Result + '  vec3 u = b - a;'#10;
  Result := Result + '  vec3 w = ro - a;'#10;
  Result := Result + '  float bu = dot(rd, u);'#10;
  Result := Result + '  float cu = dot(u, u);'#10;
  Result := Result + '  float dw = dot(rd, w);'#10;
  Result := Result + '  float ew = dot(u, w);'#10;
  Result := Result + '  float denom = cu - bu * bu; // |rd| == 1'#10;
  Result := Result + '  float t = 0.0;'#10;
  Result := Result + '  if (denom > 1e-9) t = (ew - dw * bu) / denom;'#10;
  Result := Result + '  t = clamp(t, 0.0, 1.0);'#10;
  Result := Result + '  float s = max(t * bu - dw, 0.0);'#10;
  Result := Result + '  return length(ro + rd * s - (a + u * t));'#10;
  Result := Result + '}'#10;
  Result := Result + ''#10;
  Result := Result + 'void main() {'#10;
  Result := Result + '  ivec2 pix = ivec2(gl_GlobalInvocationID.xy);'#10;
  Result := Result + '  if (pix.x < 0 || pix.y < 0 || pix.x >= int(uRes.x) || pix.y >= int(uRes.y)) return;'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- Primary camera ray (pinhole through the pixel centre) --------------'#10;
  Result := Result + '  vec2 ndc = ((vec2(pix) + 0.5) / uRes) * 2.0 - 1.0;'#10;
  Result := Result + '  ndc.y = -ndc.y; // screen Y grows down, world Y grows up'#10;
  Result := Result + '  vec3 rd = normalize(uCamFwd + uCamRight * (ndc.x * uTanFov.x)'#10;
  Result := Result + '                                 + uCamUp * (ndc.y * uTanFov.y));'#10;
  Result := Result + '  vec3 ro = uCamPos;'#10;
  Result := Result + ''#10;
  Result := Result + '  vec3 acc = vec3(0.0);'#10;
  Result := Result + '  float trans = 1.0;'#10;
  Result := Result + '  ivec3 hitVoxel = ivec3(-1);'#10;
  Result := Result + '  uint hitCell = 0u;'#10;
  Result := Result + '  vec3 hitPos = vec3(0.0);'#10;
  Result := Result + '  int lastAxis = -1;'#10;
  Result := Result + '  int lastStep = 1;'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- Ray/AABB clip against the simulation box ---------------------------'#10;
  Result := Result + '  vec3 rdSafe = rd;'#10;
  Result := Result + '  if (abs(rdSafe.x) < 1e-7) rdSafe.x = 1e-7;'#10;
  Result := Result + '  if (abs(rdSafe.y) < 1e-7) rdSafe.y = 1e-7;'#10;
  Result := Result + '  if (abs(rdSafe.z) < 1e-7) rdSafe.z = 1e-7;'#10;
  Result := Result + '  vec3 invR = 1.0 / rdSafe;'#10;
  Result := Result + '  vec3 ta = (BOX_MIN - ro) * invR;'#10;
  Result := Result + '  vec3 tb = (BOX_MAX - ro) * invR;'#10;
  Result := Result + '  vec3 tmin3 = min(ta, tb);'#10;
  Result := Result + '  vec3 tmax3 = max(ta, tb);'#10;
  Result := Result + '  float tEnter = max(max(tmin3.x, tmin3.y), tmin3.z);'#10;
  Result := Result + '  float tExit = min(min(tmax3.x, tmax3.y), tmax3.z);'#10;
  Result := Result + ''#10;
  Result := Result + '  if (tExit > max(tEnter, 0.0)) {'#10;
  Result := Result + '    // ---- 3D DDA voxel traversal ------------------------------------------'#10;
  Result := Result + '    float t = max(tEnter, 0.0) + 1e-5;'#10;
  Result := Result + '    vec3 pos = ro + rd * t;'#10;
  Result := Result + '    ivec3 vox = ivec3(clamp((pos - BOX_MIN) / VOX_SIZE,'#10;
  Result := Result + '                             vec3(0.0), vec3(95.0, 79.0, 95.0)));'#10;
  Result := Result + '    ivec3 stp = ivec3(sign(rd));'#10;
  Result := Result + '    vec3 tDelta = abs(VOX_SIZE * invR);'#10;
  Result := Result + '    vec3 tMax = vec3(0.0);'#10;
  Result := Result + '    tMax.x = ((vox.x + (stp.x > 0 ? 1 : 0)) * VOX_SIZE.x + BOX_MIN.x - ro.x) * invR.x;'#10;
  Result := Result + '    tMax.y = ((vox.y + (stp.y > 0 ? 1 : 0)) * VOX_SIZE.y + BOX_MIN.y - ro.y) * invR.y;'#10;
  Result := Result + '    tMax.z = ((vox.z + (stp.z > 0 ? 1 : 0)) * VOX_SIZE.z + BOX_MIN.z - ro.z) * invR.z;'#10;
  Result := Result + '    float tCur = t;'#10;
  Result := Result + '    float liquidRun = 0.0;'#10;
  Result := Result + ''#10;
  Result := Result + '    for (int i = 0; i < 320; i++) {'#10;
  Result := Result + '      if (inBounds(vox)) {'#10;
  Result := Result + '        uint cv = vx[voxIndex(vox)];'#10;
  Result := Result + '        uint m = voxMat(cv);'#10;
  Result := Result + '        if (m != MAT_EMPTY) {'#10;
  Result := Result + '          vec3 entry = ro + rd * tCur;'#10;
  Result := Result + '          bool opaque = isSolidMat(m) || isPowderMat(m);'#10;
  Result := Result + '          if (opaque) {'#10;
  Result := Result + '            // surface-culled first hit: stop here, remember the face'#10;
  Result := Result + '            hitVoxel = vox; hitCell = cv; hitPos = entry;'#10;
  Result := Result + '            break;'#10;
  Result := Result + '          }'#10;
  Result := Result + '          // translucent liquid / gas: soft round splat with depth absorption'#10;
  Result := Result + '          vec3 center = voxelCenter(vox);'#10;
  Result := Result + '          float rr = length(entry - center) / (VOX_SIZE.x * 0.72);'#10;
  Result := Result + '          float splat = clamp(1.0 - smoothstep(0.45, 1.15, rr), 0.0, 1.0);'#10;
  Result := Result + '          liquidRun += 1.0;'#10;
  Result := Result + '          float a = matAlpha(m) * (0.40 + 0.60 * splat);'#10;
  Result := Result + '          a = min(a + 0.015 * max(liquidRun - 3.0, 0.0), 0.95); // deeper = denser'#10;
  Result := Result + '          vec3 c = matAlbedo(m, vox, cv) * (0.45 + 0.55 * splat);'#10;
  Result := Result + '          c += matEmissive(m, vox) * (0.35 + 0.75 * splat);'#10;
  Result := Result + '          c *= exp(-0.045 * max(liquidRun - 4.0, 0.0)); // depth tint absorption'#10;
  Result := Result + '          acc += trans * a * c;'#10;
  Result := Result + '          trans *= (1.0 - a);'#10;
  Result := Result + '          if (trans < 0.03) break;'#10;
  Result := Result + '        } else {'#10;
  Result := Result + '          liquidRun = 0.0;'#10;
  Result := Result + '        }'#10;
  Result := Result + '      }'#10;
  Result := Result + '      // advance to the next voxel boundary'#10;
  Result := Result + '      int axis = 0;'#10;
  Result := Result + '      float tm = tMax.x;'#10;
  Result := Result + '      if (tMax.y < tm) { axis = 1; tm = tMax.y; }'#10;
  Result := Result + '      if (tMax.z < tm) { axis = 2; tm = tMax.z; }'#10;
  Result := Result + '      lastAxis = axis;'#10;
  Result := Result + '      lastStep = (axis == 0) ? stp.x : ((axis == 1) ? stp.y : stp.z);'#10;
  Result := Result + '      tCur = tm;'#10;
  Result := Result + '      if (axis == 0) { vox.x += stp.x; tMax.x += tDelta.x; }'#10;
  Result := Result + '      else if (axis == 1) { vox.y += stp.y; tMax.y += tDelta.y; }'#10;
  Result := Result + '      else { vox.z += stp.z; tMax.z += tDelta.z; }'#10;
  Result := Result + '      if (tCur > tExit) break;'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- Shade the opaque hit (surface culling: first hit only) ------------'#10;
  Result := Result + '  if (hitVoxel.x >= 0) {'#10;
  Result := Result + '    // face normal from the crossed boundary axis (fallback: view opposing)'#10;
  Result := Result + '    vec3 nrm = -rd;'#10;
  Result := Result + '    if (lastAxis == 0) nrm = vec3(-float(lastStep), 0.0, 0.0);'#10;
  Result := Result + '    else if (lastAxis == 1) nrm = vec3(0.0, -float(lastStep), 0.0);'#10;
  Result := Result + '    else if (lastAxis == 2) nrm = vec3(0.0, 0.0, -float(lastStep));'#10;
  Result := Result + '    // rounded / beveled voxel look: blend the face normal with the offset'#10;
  Result := Result + '    // from the voxel centre -> soft round CHAOS particle splats'#10;
  Result := Result + '    vec3 center = voxelCenter(hitVoxel);'#10;
  Result := Result + '    vec3 nLocal = clamp((hitPos - center) / (0.5 * VOX_SIZE), -1.0, 1.0);'#10;
  Result := Result + '    vec3 n = normalize(nrm * 1.30 + nLocal * 0.90);'#10;
  Result := Result + ''#10;
  Result := Result + '    // cheap 6-neighbour ambient occlusion'#10;
  Result := Result + '    float occ = 0.0;'#10;
  Result := Result + '    for (int k = 0; k < 6; k++) {'#10;
  Result := Result + '      ivec3 q = hitVoxel + NEIGH6[k];'#10;
  Result := Result + '      if (inBounds(q) && voxMat(vx[voxIndex(q)]) != MAT_EMPTY) occ += 1.0;'#10;
  Result := Result + '    }'#10;
  Result := Result + '    float ao = 1.0 - 0.40 * clamp(occ / 5.0, 0.0, 1.0);'#10;
  Result := Result + ''#10;
  Result := Result + '    uint m = voxMat(hitCell);'#10;
  Result := Result + '    float vary = 0.88 + 0.24 * voxelRnd(hitVoxel);'#10;
  Result := Result + '    vec3 albedo = matAlbedo(m, hitVoxel, hitCell)'#10;
  Result := Result + '                * ((m == MAT_GLITCH || m == MAT_FIRE) ? 1.0 : vary);'#10;
  Result := Result + '    vec3 L = normalize(vec3(0.42, 0.82, 0.38));'#10;
  Result := Result + '    float diff = 0.30 + 0.70 * max(dot(n, L), 0.0);'#10;
  Result := Result + '    vec3 hv = normalize(L - rd);'#10;
  Result := Result + '    float spec = pow(max(dot(n, hv), 0.0), 42.0) * 0.55;'#10;
  Result := Result + '    float fres = pow(1.0 - max(dot(n, -rd), 0.0), 2.6);'#10;
  Result := Result + '    vec3 col = albedo * diff * ao;'#10;
  Result := Result + '    col += vec3(spec) * ao;'#10;
  Result := Result + '    col += matEmissive(m, hitVoxel);'#10;
  Result := Result + '    col += matRimColor(m) * fres * matRimStrength(m);'#10;
  Result := Result + '    acc += trans * col;'#10;
  Result := Result + '    trans = 0.0;'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- Background gradient + vignette ------------------------------------'#10;
  Result := Result + '  vec2 uv = vec2(pix) / uRes;'#10;
  Result := Result + '  vec3 bg = mix(vec3(0.010, 0.014, 0.028), vec3(0.036, 0.052, 0.095),'#10;
  Result := Result + '                 clamp(1.0 - uv.y, 0.0, 1.0));'#10;
  Result := Result + '  float vig = 1.0 - 0.55 * pow(clamp(length(uv - 0.5) * 1.30, 0.0, 1.0), 2.2);'#10;
  Result := Result + '  acc += trans * bg * vig;'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- Glass box wireframe (12 edges) ------------------------------------'#10;
  Result := Result + '  vec3 corner[8] = vec3[8]('#10;
  Result := Result + '    BOX_MIN,'#10;
  Result := Result + '    vec3(BOX_MAX.x, BOX_MIN.y, BOX_MIN.z),'#10;
  Result := Result + '    vec3(BOX_MIN.x, BOX_MAX.y, BOX_MIN.z),'#10;
  Result := Result + '    vec3(BOX_MAX.x, BOX_MAX.y, BOX_MIN.z),'#10;
  Result := Result + '    vec3(BOX_MIN.x, BOX_MIN.y, BOX_MAX.z),'#10;
  Result := Result + '    vec3(BOX_MAX.x, BOX_MIN.y, BOX_MAX.z),'#10;
  Result := Result + '    vec3(BOX_MIN.x, BOX_MAX.y, BOX_MAX.z),'#10;
  Result := Result + '    BOX_MAX);'#10;
  Result := Result + '  int edges[24] = int[24]('#10;
  Result := Result + '    0, 1, 0, 2, 1, 3, 2, 3, 4, 5, 4, 6, 5, 7, 6, 7, 0, 4, 1, 5, 2, 6, 3, 7);'#10;
  Result := Result + '  float edge = 0.0;'#10;
  Result := Result + '  for (int e = 0; e < 12; e++) {'#10;
  Result := Result + '    vec3 a = corner[edges[e * 2]];'#10;
  Result := Result + '    vec3 b = corner[edges[e * 2 + 1]];'#10;
  Result := Result + '    float d = distRaySeg(ro, rd, a, b);'#10;
  Result := Result + '    edge += exp(-pow(d / 0.0016, 2.0)) + 0.30 * exp(-pow(d / 0.011, 2.0));'#10;
  Result := Result + '  }'#10;
  Result := Result + '  acc += vec3(0.40, 0.62, 0.85) * min(edge, 1.8) * 0.30;'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- 3D cursor preview sphere -------------------------------------------'#10;
  Result := Result + '  if (uCursorVisible == 1) {'#10;
  Result := Result + '    vec3 oc = uCursorPos - ro;'#10;
  Result := Result + '    float tc = dot(oc, rd);'#10;
  Result := Result + '    if (tc > 0.0) {'#10;
  Result := Result + '      float d2 = dot(oc, oc) - tc * tc;'#10;
  Result := Result + '      float d = sqrt(max(d2, 0.0));'#10;
  Result := Result + '      float r = max(uCursorRadius, 0.006);'#10;
  Result := Result + '      float rim = exp(-pow((d - r) / (r * 0.16), 2.0));'#10;
  Result := Result + '      float core = (d < r) ? 0.16 : 0.0;'#10;
  Result := Result + '      float pulse = 0.72 + 0.28 * sin(uTime * 5.5);'#10;
  Result := Result + '      acc += vec3(0.35, 0.95, 1.00) * (rim * 0.85 + core) * pulse;'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- Dither & write the pixel -------------------------------------------'#10;
  Result := Result + '  float dith = float(pcgHash(uint(pix.x) * 1973u + uint(pix.y) * 9277u'#10;
  Result := Result + '                     + uint(uTime * 64.0)) & 1023u) / 1048576.0;'#10;
  Result := Result + '  imageStore(imgOut, pix, vec4(max(acc + dith, 0.0), 1.0));'#10;
  Result := Result + ''#10;
  Result := Result + '  // ---- Mouse pick: the exact same DDA result for the CPU brush ------------'#10;
  Result := Result + '  if (uPickActive == 1 && pix == ivec2(uMousePix)) {'#10;
  Result := Result + '    if (hitVoxel.x >= 0) {'#10;
  Result := Result + '      pick[0] = 1.0;'#10;
  Result := Result + '      pick[1] = float(voxIndex(hitVoxel));'#10;
  Result := Result + '      pick[2] = hitPos.x;'#10;
  Result := Result + '      pick[3] = hitPos.y;'#10;
  Result := Result + '      pick[4] = hitPos.z;'#10;
  Result := Result + '      vec3 pn = (lastAxis == 0) ? vec3(-float(lastStep), 0.0, 0.0)'#10;
  Result := Result + '              : ((lastAxis == 1) ? vec3(0.0, -float(lastStep), 0.0)'#10;
  Result := Result + '              : ((lastAxis == 2) ? vec3(0.0, 0.0, -float(lastStep)) : vec3(0.0, 1.0, 0.0)));'#10;
  Result := Result + '      pick[5] = pn.x;'#10;
  Result := Result + '      pick[6] = pn.y;'#10;
  Result := Result + '      pick[7] = pn.z;'#10;
  Result := Result + '    } else {'#10;
  Result := Result + '      // fall back to the ground plane (used when the box is still empty)'#10;
  Result := Result + '      float gy = BOX_MIN.y + (float(uGroundY) + 0.5) * VOX_SIZE.y;'#10;
  Result := Result + '      float tg = (gy - ro.y) / rd.y;'#10;
  Result := Result + '      vec3 gp = ro + rd * tg;'#10;
  Result := Result + '      if (tg > 0.0 && gp.x >= BOX_MIN.x && gp.x <= BOX_MAX.x'#10;
  Result := Result + '          && gp.z >= BOX_MIN.z && gp.z <= BOX_MAX.z) {'#10;
  Result := Result + '        pick[0] = 2.0;'#10;
  Result := Result + '        pick[1] = -1.0;'#10;
  Result := Result + '        pick[2] = gp.x;'#10;
  Result := Result + '        pick[3] = gp.y;'#10;
  Result := Result + '        pick[4] = gp.z;'#10;
  Result := Result + '        pick[5] = 0.0;'#10;
  Result := Result + '        pick[6] = 1.0;'#10;
  Result := Result + '        pick[7] = 0.0;'#10;
  Result := Result + '      } else {'#10;
  Result := Result + '        pick[0] = 0.0; // miss'#10;
  Result := Result + '      }'#10;
  Result := Result + '    }'#10;
  Result := Result + '  }'#10;
  Result := Result + '}'#10;
end;

end.
