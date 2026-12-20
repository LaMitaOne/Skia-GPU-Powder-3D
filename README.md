Skia-GPU-Powder-3D 1.0
================================================================================
            
[![Ask DeepWiki](https://deepwiki.com/badge.svg)](https://deepwiki.com/LaMitaOne/Skia-GPU-Powder-3D)    
      
<img height="500" alt="Unbenannt" src="https://github.com/user-attachments/assets/73d55dc3-0891-4bd5-972d-b24809f5972a" />
    
Sample Video: https://youtu.be/KOY9rjnF24E   

A 100% GPU-accelerated 3D Falling Sand & Voxel Physics Sandbox for Delphi
(FireMonkey / FMX) powered by OpenGL 4.3 Compute Shaders and Skia4Delphi.

All simulation passes (commands, 3D detonations, race-free atomicCompSwap
movement planning, material reactions, and real-time 3D DDA raymarching) run
completely on the GPU inside a 96x80x96 voxel volume (737,280 cells) with zero
per-voxel CPU overhead.


FEATURES
--------------------------------------------------------------------------------
- 100% GPU Compute Voxel Engine:
  5-pass OpenGL 4.3 compute pipeline (Commands -> Detonate -> Plan -> Physics ->
  Render) using ping-pong std430 SSBOs, race-free atomicCompSwap claim
  resolution, and mutual-swap support (gases rising through liquids without
  deadlocks).

- Structural Statics & 3D Explosions:
  Blasted Wall and Wood blocks lose integrity and collapse as dynamic rubble;
  supported structures heal back over time. Explosives (Nitro, Gunpowder) and
  pressurized Lava trigger spherical 3D blast waves, crater carving, ignition,
  and knockback debris.

- Real-Time 3D DDA Raymarching:
  Per-pixel voxel raymarcher with surface-culled opaque shading, directional
  lighting, 6-neighbor ambient occlusion, rim glow, translucent liquids/gases
  with depth absorption, glass-box wireframe bounds, and GPU mouse-ray picking.

- 18 Interactive Materials:
  Sand, Water, Oil, Lava, Acid, Nitro, Salt, Powder, Wall, Wood, Plant, Ice,
  Fire, Steam, Glitch, Tap (cloner), Erase, and Air.

- Built-In 3D Presets:
  * Volcano  - Stone volcano cone with a glowing crater lava lake, fire sparks,
               side pools, and a surrounding sand ring.
  * Terraces - Massive stepped stone terraces fed by an endless water Tap,
               creating a continuous waterfall with pools, plants, and sand.
  * Glitch   - Self-decaying 3D corruption cube rigged with Nitro, Fire, and
               Gunpowder charges above a water basin.

- Zero-Copy Skia UI & Dockable Sidebar:
  Custom TSkiaCustomThreadedBase control with async PBO readback, automatic
  half-resolution scaling for large viewports, 3D cursor preview sphere, and a
  dockable Skia sidebar (left or right).


CONTROLS
--------------------------------------------------------------------------------
- Left Mouse Button (Hold/Drag) : Paint/spray selected material onto the 3D surface
- Right / Middle Mouse Drag     : Orbit camera (yaw / pitch) around the target
- Mouse Wheel                   : Zoom in / out
- WASD / Arrow Keys             : Pan camera look-at target on the XZ plane
- Q / E                         : Lower / raise camera look-at height
- Home                          : Reset camera position, angle, and zoom
- Dockable Skia Sidebar         : Switch sidebar side (Left/Right), select
                                  materials, adjust brush radius (- / +),
                                  Reset simulation, or load 3D presets


REQUIREMENTS
--------------------------------------------------------------------------------
- Delphi 11 / 12 / 13 (Win32 / Win64 FireMonkey with Skia4Delphi enabled)
- Windows GPU supporting OpenGL 4.3+ (NVIDIA, AMD, or Intel integrated graphics)
- Zero external DLLs or third-party packages required (pure Windows OpenGL32 +
  Skia4Delphi)


RELATED PROJECTS
--------------------------------------------------------------------------------
- Skia-Powder                   : https://github.com/LaMitaOne/Skia-Powder
- SkiaCustomThreadedBase        : https://github.com/LaMitaOne/SkiaCustomThreadedBase
- Yutani-Building-better-worlds : https://github.com/LaMitaOne/Yutani-Building-better-worlds
