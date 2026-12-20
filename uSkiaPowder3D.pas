{*******************************************************************************
  SkiaPowder3D v1.0 (Skia4Delphi + OpenGL 4.3 Compute Shader Hybrid)
********************************************************************************

  Real-time 3D voxel falling-sand simulation rendered inside an FMX
  Skia4Delphi control (TSkiaCustomThreadedBase derivative), visually inspired
  by the glowing, soft-particle look of Yutani C.H.A.O.S.

  The whole simulation lives on the GPU. A dedicated offscreen OpenGL 4.3
  Core context is created inside the background render thread (exactly like
  uSkiaGPULiquid) and drives five compute passes per frame:

    1. COMMANDS  - applies brush strokes / clear / 3D presets to the grid.
    2. DETONATE  - 3D sphere explosions (Nitro / gunpowder / volcano) with
                   integrity damage, ignition and knockback velocity.
    3. PLAN      - per-voxel movement intents + atomic destination claims
                   (powders and collapsed rubble slide into all 8 diagonal
                   directions -> real 3D sand cones; liquids displace by
                   density; gases rise).
    4. PHYSICS   - resolves the claims into the ping-pong voxel SSBO and runs
                   the receiver-side reaction table for all 18 materials of
                   uSkiaPowder.pas lifted into 3D, including structural statics
                   and integrity healing for Wall and Wood.
    5. RENDER    - per-pixel 3D DDA voxel raymarcher with soft round particle
                   splats, translucency with depth absorption, rim glow,
                   ambient occlusion, a glass box wireframe and the 3D cursor
                   preview sphere.

  The finished frame is wrapped zero-overhead via TSkImage.MakeFromRaster
  (GL_BGRA -> BGRA8888, async ping-pong PBO readback, same as uSkiaGPULiquid)
  and composited onto the Skia canvas together with a clickable, dockable
  built-in sidebar (left or right) and info overlay - the calling form only
  has to drop the component and set Active := True.

  World: 96 x 80 x 96 = 737,280 voxels in a ping-pong SSBO (one uint32 per
  voxel: material | life | velocity | tap-spawn | integrity), dispatched in
  (24, 20, 24) workgroups of local_size 4x4x4.

  Controls:
    - Left mouse  : spray the selected material onto the picked 3D surface
                    (exact 3D-DDA ray pick, ground plane fallback when the
                    box is empty), with a glowing 3D cursor preview sphere.
    - Right / middle mouse drag : orbit the 3D camera (yaw / pitch).
    - Mouse wheel : zoom.
    - WASD / Arrow keys : pan the camera look-at target on the XZ plane.
    - Q / E       : lower / raise the camera look-at height.
    - Home        : reset camera target, orbit angles and zoom.
    - Built-in Skia sidebar: dock left/right switch, 18 materials, brush size,
      reset and the presets "Volcano", "Terraces" and "Glitch".

  Key Features:
    - Zero external dependencies (pure Windows OpenGL32 + Skia4Delphi)
    - Race-free GPU cellular automata via claim buffer + mutual-swap protocol
    - Structural statics with integrity healing and dynamic rubble collapse
    - Ping-pong voxel SSBO + ping-pong blast queues + ping-pong PBO readback
    - All wglGetProcAddress loaders carried over from uSkiaGPULiquid,
      including the glActiveTexture LoadLibrary fallback
    - Automatic half-resolution output scaling for smooth fullscreen playback
    - Accurate GPU compute-thread RealFPS measurement

  Author:  Lara Miriam Tamy Reschke
  License: MIT

*******************************************************************************}
unit uSkiaPowder3D;

interface

uses
  System.SysUtils, System.Types, System.Classes, System.Math, System.UITypes,
  System.SyncObjs, Winapi.Windows, FMX.Types, FMX.Controls, FMX.Skia,
  System.Skia, uSkiaCustomThreadedBase, uSkiaPowder3DShaders;

const
  { Voxel world dimensions - must match the GLSL constants }
  GRID_X = 96;
  GRID_Y = 80;
  GRID_Z = 96;
  GRID_VOXELS = GRID_X * GRID_Y * GRID_Z; // 737,280 voxels

  { Compute dispatch shape: (24, 20, 24) workgroups of 4x4x4 }
  WORKGROUPS_X = GRID_X div 4; // 24
  WORKGROUPS_Y = GRID_Y div 4; // 20
  WORKGROUPS_Z = GRID_Z div 4; // 24

  { Command buffer (8 uints per command, see SRC_COMMANDS) }
  MAX_COMMANDS = 128;
  CMD_FIELD_COUNT = 8;
  CMD_SPHERE = 1;
  CMD_CLEAR = 2;
  CMD_BOX = 3;
  CMD_SHELL = 4;

  { Blast queue: [0] = count, then voxelIdx, radius*4, force triples }
  BLAST_QUEUE_MAX = 16;
  BLAST_QUEUE_UINTS = 64;

  { Pick result: 8 floats (mode, voxelIdx, hit xyz, normal xyz) }
  PICK_DATA_FLOATS = 8;
  PICK_DATA_BYTES = PICK_DATA_FLOATS * 4;

  { World-space box of the simulation (mirror of the shader constants) }
  BOX_MIN_X = -0.60;
  BOX_MIN_Y = -0.50;
  BOX_MIN_Z = -0.60;
  BOX_MAX_X = 0.60;
  BOX_MAX_Y = 0.50;
  BOX_MAX_Z = 0.60;
  VOXEL_WORLD = 0.0125;

  { Camera }
  CAMERA_FOV_Y = 52 * PI / 180.0;

  { Toolbar button ids }
  BTN_BRUSH_MINUS = 100;
  BTN_BRUSH_PLUS = 101;
  BTN_RESET = 102;
  BTN_PRESET_FIRST = 103; // 103..105 -> presets
  BTN_DOCK_SWITCH = 106;

type
  { 3D scene presets (also reachable from code via LoadPreset) }
  TPowder3DPreset = (pdVolcano, pdTerraces, pdGlitchCube);

  { Simple 3D vector used for the orbit camera }
  TVec3 = record
    X, Y, Z: Single;
  end;

  {$SCOPEDENUMS ON}
  TMaterialType = (
    mtEmpty, mtSand, mtWater, mtWall, mtWood, mtFire,
    mtPowder, mtNitro, mtGlitch, mtTap, mtEraser, mtOil,
    mtLava, mtSteam, mtAcid, mtSalt, mtPlant, mtIce
  );
  {$SCOPEDENUMS OFF}


  { Toolbar button kinds for layout + hit-testing (used on both threads) }
    TPowderButtonKind = (bkMaterial, bkDock, bkBrushMinus, bkBrushPlus, bkReset, bkPreset);

  TPowderButton = record
    Kind: TPowderButtonKind;
    ID: Integer;
    Rect: TRectF;
  end;

  TPowderToolbar = record
    Buttons: array[0..25] of TPowderButton;
    Count: Integer;
    BarRect: TRectF;
    ShowLabels: Boolean;
  end;

  { Material toolbar entry (18 materials, same order as the buttons) }
  TMaterialButtonDef = record
    Mat: TMaterialType;
    Caption: string;
    Swatch: TAlphaColor;
  end;

  TSkiaGPUPowder3D = class(TSkiaCustomThreadedBase)
  private
    { Offscreen OpenGL 4.3 context - created ONLY on the render/worker thread }
    FDummyWnd: HWND;
    FDummyDC: HDC;
    FGLContext: HGLRC;
    FGLInitialized: Boolean;
    FGLFailed: Boolean;
    FErrorMsg: string;

    { True while the mouse is over the sidebar or info panel (worker thread) }
    FOverUI: Boolean;

    { Compute programs }
    FCmdProgram: Cardinal;
    FDetonateProgram: Cardinal;
    FPlanProgram: Cardinal;
    FPhysProgram: Cardinal;
    FRenderProgram: Cardinal;

    { GPU buffers }
    FVoxels: array[0..1] of Cardinal;      // ping-pong voxel SSBOs
    FPlanBuf: Cardinal;                     // movement intents
    FClaimBuf: Cardinal;                    // atomic destination claims
    FCmdBuf: Cardinal;                      // CPU command list upload
    FBlastQueue: array[0..1] of Cardinal;   // ping-pong explosion queues
    FPickBuf: Cardinal;                      // GPU mouse pick result
    FPickPBOs: array[0..1] of Cardinal;     // pick readback ping-pong
    FGridIndex: Integer;                    // 0/1: which voxel buffer is current
    FBlastIndex: Integer;                   // 0/1: which blast queue is read
    FFrame: Cardinal;

    { Output texture + async image readback (like uSkiaGPULiquid) }
    FOutputTex: Cardinal;
    FTexWidth: Integer;
    FTexHeight: Integer;
    FPixelBuffer: TBytes;
    FPBOs: array[0..1] of Cardinal;
    FPBOSize: NativeInt;
    FPBOIndex: Integer;
    FPBOHasData: Boolean;

    { Uniform locations }
    FLocCmd_Frame: Integer;
    FLocCmd_Count: Integer;
    FLocDet_Frame: Integer;
    FLocPlan_Frame: Integer;
    FLocPhys_Frame: Integer;
    FLocR_Res: Integer;
    FLocR_CamPos: Integer;
    FLocR_CamFwd: Integer;
    FLocR_CamRight: Integer;
    FLocR_CamUp: Integer;
    FLocR_TanFov: Integer;
    FLocR_Time: Integer;
    FLocR_GroundY: Integer;
    FLocR_MousePix: Integer;
    FLocR_PickActive: Integer;
    FLocR_CursorPos: Integer;
    FLocR_CursorRadius: Integer;
    FLocR_CursorVisible: Integer;

    { Shared UI state (guarded by FParamLock) }
    FParamLock: TCriticalSection;
    FMousePos: TPointF;
    FPainting: Boolean;
    FOrbiting: Boolean;
    FOrbitLast: TPointF;
    FSelectedMaterial: TMaterialType;
    FBrushRadius: Integer;
    FPendingPreset: Integer;
    FPendingClear: Boolean;
    FGroundLevel: Integer;
    FSidebarRight: Boolean;          // toolbar on the right side of the viewport

    { Orbit camera state (guarded by FParamLock) }
    FYaw: Single;
    FPitch: Single;
    FDist: Single;
    FTargetX, FTargetY, FTargetZ: Single; // camera look-at target (pannable)

    { Mouse pick result (worker thread only) }
    FPickData: array[0..PICK_DATA_FLOATS - 1] of Single;
    FPickHasData: Boolean;
    FPickIndex: Integer;
    FPickMode: Integer;               // 0 = miss, 1 = voxel hit, 2 = ground
    FPickX, FPickY, FPickZ: Integer;  // hit voxel
    FPickNX, FPickNY, FPickNZ: Single; // hit surface normal
    FPickGX, FPickGZ: Integer;        // ground plane hit column

    { Viewport size of the last frame (worker thread only) }
    FViewW: Integer;
    FViewH: Integer;

    { Command list (worker thread only) }
    FCmdData: array[0..MAX_COMMANDS * CMD_FIELD_COUNT - 1] of Cardinal;
    FCmdCount: Integer;

    { Compute-thread FPS measurement }
    FGPUFrameCount: Integer;
    FGPULastTime: Double;
    FGPURealFPS: Integer;

    { GL plumbing }
    function InitOffscreenGL: Boolean;
    procedure CleanupOffscreenGL;
    procedure EnsureOutputTexture(W, H: Integer);
    procedure CreateZeroSSBO(var Buf: Cardinal; SizeBytes: NativeInt; ClearValue: Cardinal);
    procedure DispatchPowder3D(const ATime, ADeltaTime: Double; ViewW, ViewH, SimW, SimH: Integer);

    { Command list + presets }
    procedure AddCmd(const Fields: array of Cardinal);
    procedure AddClearCmd;
    procedure AddSphereCmd(AX, AY, AZ, ARadius: Integer; AMat: TMaterialType; AScatter: Boolean);
    procedure AddBoxCmd(AX0, AX1, AY0, AY1, AZ0, AZ1: Integer; AMat: TMaterialType);
    procedure AddShellCmd(ACX, ACZ, AY0, AY1: Integer; AOuter, AInner: Single; AMat: TMaterialType);
    procedure BuildPresetCommands(APreset: Integer);
    procedure BuildCommands;

    { Pick + camera }
    procedure UpdatePickFromData;
    function ComputePaintCenter(AMat: TMaterialType; ALevel: Integer; out CX, CY, CZ: Integer): Boolean;
    procedure ComputeCamera(out Eye, Fwd, Right, Up: TVec3);

    { HUD (drawn in RenderEffect on the worker thread) }
    function ComputeToolbar(W, H: Single): TPowderToolbar;
    function HitTestToolbar(X, Y, W, H: Single): Integer;
    procedure ToolbarClicked(ID: Integer);
    procedure DrawHUD(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);

    { Setters }
    procedure SetSelectedMaterial(Value: TMaterialType);
    procedure SetBrushRadius(Value: Integer);
    procedure SetGroundLevel(Value: Integer);
    procedure SetSidebarRight(Value: Boolean);
    function GetRealFPS: Integer;
  protected
    procedure RenderEffect(const ACanvas: ISkCanvas; const ADest: TRectF; const ATime: Double); override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Single); override;
    procedure MouseMove(Shift: TShiftState; X, Y: Single); override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Single); override;
    procedure MouseWheel(Shift: TShiftState; WheelDelta: Integer; var Handled: Boolean); override;
    procedure KeyDown(var Key: Word; var KeyChar: Char; Shift: TShiftState); override;
    procedure KeyUp(var Key: Word; var KeyChar: Char; Shift: TShiftState); override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;

    { Queues a 3D scene preset for the next frame (also on the toolbar) }
    procedure LoadPreset(APreset: TPowder3DPreset);

    { Clears the whole voxel box on the next frame }
    procedure ResetSimulation;

    function GetMaterialName(MatType: TMaterialType): string;

    property RealFPS: Integer read GetRealFPS;
    property SelectedMaterial: TMaterialType read FSelectedMaterial write SetSelectedMaterial;
    property BrushRadius: Integer read FBrushRadius write SetBrushRadius;
    property GroundLevel: Integer read FGroundLevel write SetGroundLevel;
    { Toolbar/sidebar side: True = right (default), False = left }
    property SidebarRight: Boolean read FSidebarRight write SetSidebarRight;
  end;

implementation

const
  { OpenGL constants (same set as uSkiaGPULiquid + copy/pick extensions) }
  GL_COMPUTE_SHADER = $91B9;
  GL_COMPILE_STATUS = $8B81;
  GL_LINK_STATUS = $8B82;
  GL_SHADER_STORAGE_BARRIER_BIT = $2000;
  GL_SHADER_IMAGE_ACCESS_BARRIER_BIT = $0020;
  GL_TEXTURE_FETCH_BARRIER_BIT = $0008;
  GL_FALSE = 0;
  GL_SHADER_STORAGE_BUFFER = $90D2;
  GL_DYNAMIC_COPY = $88EA;
  GL_TEXTURE_2D = $0DE1;
  GL_RGBA8 = $8058;
  GL_BGRA = $80E1;
  GL_UNSIGNED_BYTE = $1401;
  GL_LINEAR = $2601;
  GL_TEXTURE_MIN_FILTER = $2801;
  GL_TEXTURE_MAG_FILTER = $2800;
  GL_TEXTURE_WRAP_S = $2802;
  GL_TEXTURE_WRAP_T = $2803;
  GL_CLAMP_TO_EDGE = $812F;
  GL_R32UI = $8234;              // 32-bit uint internal format (glClearBufferData)
  GL_RED_INTEGER = $8D94;        // texture format (single uint channel)
  GL_UNSIGNED_INT = $1405;        // texture type
  GL_WRITE_ONLY = $88B9;
  GL_READ_WRITE = $88BA;
  GL_PIXEL_PACK_BUFFER = $88EB;  // PBO target for async readback
  GL_STREAM_READ = $88E1;
  GL_MAP_READ_BIT = $0001;
  GL_COPY_READ_BUFFER = $8F36;   // glCopyBufferSubData sources
  GL_COPY_WRITE_BUFFER = $8F37;
  CLAIM_NONE_VALUE = Cardinal($FFFFFFFF);
  SIDEBAR_WIDTH = 168.0;
  INFO_PANEL_MAX_W = 460.0;
  INFO_PANEL_MIN_W = 200.0;
  INFO_PANEL_H = 52.0;
  WGL_CONTEXT_MAJOR_VERSION_ARB = $2091;
  WGL_CONTEXT_MINOR_VERSION_ARB = $2092;
  WGL_CONTEXT_PROFILE_MASK_ARB = $9126;
  WGL_CONTEXT_CORE_PROFILE_BIT_ARB = $00000001;
  GL43_ATTRIBS: array[0..6] of Integer = (WGL_CONTEXT_MAJOR_VERSION_ARB, 4, WGL_CONTEXT_MINOR_VERSION_ARB, 3, WGL_CONTEXT_PROFILE_MASK_ARB, WGL_CONTEXT_CORE_PROFILE_BIT_ARB, 0);

  { Material toolbar: 18 buttons (mtEmpty == "Air" clears dynamic cells,
    mtEraser removes even solids). Order matches the button layout. }
  MATERIAL_BUTTONS: array[0..17] of TMaterialButtonDef = (
    (Mat: TMaterialType.mtSand; Caption: 'Sand'; Swatch: $FFEDD583),
    (Mat: TMaterialType.mtWater; Caption: 'Water'; Swatch: $FF4080FF),
    (Mat: TMaterialType.mtOil; Caption: 'Oil'; Swatch: $FF7A5C2E),
    (Mat: TMaterialType.mtLava; Caption: 'Lava'; Swatch: $FFFF3300),
    (Mat: TMaterialType.mtAcid; Caption: 'Acid'; Swatch: $FFCCFF00),
    (Mat: TMaterialType.mtNitro; Caption: 'Nitro'; Swatch: $FF00FF66),
    (Mat: TMaterialType.mtSalt; Caption: 'Salt'; Swatch: $FFF2F5FF),
    (Mat: TMaterialType.mtPowder; Caption: 'Powder'; Swatch: $FF6E6E74),
    (Mat: TMaterialType.mtWall; Caption: 'Wall'; Swatch: $FF8C8C96),
    (Mat: TMaterialType.mtWood; Caption: 'Wood'; Swatch: $FF9A6238),
    (Mat: TMaterialType.mtPlant; Caption: 'Plant'; Swatch: $FF22B14C),
    (Mat: TMaterialType.mtIce; Caption: 'Ice'; Swatch: $FF99DDFF),
    (Mat: TMaterialType.mtFire; Caption: 'Fire'; Swatch: $FFFF6A22),
    (Mat: TMaterialType.mtSteam; Caption: 'Steam'; Swatch: $FFD6DAE2),
    (Mat: TMaterialType.mtGlitch; Caption: 'Glitch'; Swatch: $FFB44CFF),
    (Mat: TMaterialType.mtTap; Caption: 'Tap'; Swatch: $FFFFF3B8),
    (Mat: TMaterialType.mtEraser; Caption: 'Erase'; Swatch: $FF44444E),
    (Mat: TMaterialType.mtEmpty; Caption: 'Air'; Swatch: $FF15151E));

  PRESET_CAPTIONS: array[0..2] of string = ('Volcano', 'Terraces', 'Glitch');

type
  PFNWGLCREATECONTEXTATTRIBSARBPROC = function(hDC: HDC; hShareContext: HGLRC; const attribList: PInteger): HGLRC; stdcall;

  PFNGLCREATESHADERPROC = function(shaderType: Cardinal): Cardinal; stdcall;
  PFNGLSHADERSOURCEPROC = procedure(shader: Cardinal; count: Integer; str: PPAnsiChar; len: PInteger); stdcall;
  PFNGLCOMPILESHADERPROC = procedure(shader: Cardinal); stdcall;
  PFNGLDELETESHADERPROC = procedure(shader: Cardinal); stdcall;
  PFNGLGETSHADERIVPROC = procedure(shader: Cardinal; pname: Cardinal; params: PInteger); stdcall;
  PFNGLGETSHADERINFOLOGPROC = procedure(shader: Cardinal; bufSize: Integer; length: PInteger; infoLog: PAnsiChar); stdcall;
  PFNGLCREATEPROGRAMPROC = function: Cardinal; stdcall;
  PFNGLATTACHSHADERPROC = procedure(programObj: Cardinal; shader: Cardinal); stdcall;
  PFNGLLINKPROGRAMPROC = procedure(programObj: Cardinal); stdcall;
  PFNGLDELETEPROGRAMPROC = procedure(programObj: Cardinal); stdcall;
  PFNGLGETPROGRAMIVPROC = procedure(programObj: Cardinal; pname: Cardinal; params: PInteger); stdcall;
  PFNGLGETPROGRAMINFOLOGPROC = procedure(programObj: Cardinal; bufSize: Integer; length: PInteger; infoLog: PAnsiChar); stdcall;
  PFNGLUSEPROGRAMPROC = procedure(programObj: Cardinal); stdcall;
  PFNGLGETUNIFORMLOCATIONPROC = function(programObj: Cardinal; name: PAnsiChar): Integer; stdcall;
  PFNGLUNIFORM1FPROC = procedure(location: Integer; v: Single); stdcall;
  PFNGLUNIFORM2FPROC = procedure(location: Integer; x: Single; y: Single); stdcall;
  PFNGLUNIFORM3FPROC = procedure(location: Integer; x: Single; y: Single; z: Single); stdcall;
  PFNGLUNIFORM1IPROC = procedure(location: Integer; v: Integer); stdcall;
  PFNGLUNIFORM1UIPROC = procedure(location: Integer; v: Cardinal); stdcall;
  PFNGLCLEARBUFFERDATAPROC = procedure(target: Cardinal; internalformat: Cardinal; format: Cardinal; type_: Cardinal; data: Pointer); stdcall;
  PFNGLDISPATCHCOMPUTEPROC = procedure(num_groups_x, num_groups_y, num_groups_z: Cardinal); stdcall;
  PFNGLMEMORYBARRIERPROC = procedure(barriers: Cardinal); stdcall;
  PFNGLGENBUFFERSPROC = procedure(n: Integer; buffers: PCardinal); stdcall;
  PFNGLDELETEBUFFERSPROC = procedure(n: Integer; buffers: PCardinal); stdcall;
  PFNGLBINDBUFFERPROC = procedure(target: Cardinal; buffer: Cardinal); stdcall;
  PFNGLBUFFERDATAPROC = procedure(target: Cardinal; size: NativeInt; data: Pointer; usage: Cardinal); stdcall;
  PFNGLCOPYBUFFERSUBDATAPROC = procedure(readTarget, writeTarget: Cardinal; readOffset, writeOffset, size: NativeInt); stdcall;
  PFNGLMAPBUFFERRANGEPROC = function(target: Cardinal; offset: NativeInt; length: NativeInt; access: Cardinal): Pointer; stdcall;
  PFNGLUNMAPBUFFERPROC = function(target: Cardinal): ByteBool; stdcall;
  PFNGLBINDBUFFERBASEPROC = procedure(target: Cardinal; index: Cardinal; buffer: Cardinal); stdcall;
  PFNGLTEXSTORAGE2DPROC = procedure(target: Cardinal; levels: Integer; internalformat: Cardinal; width, height: Integer); stdcall;
  PFNGLBINDIMAGETEXTUREPROC = procedure(unit_: Cardinal; texture: Cardinal; level: Integer; layered: Byte; layer: Integer; access: Cardinal; format: Cardinal); stdcall;

function wglGetProcAddress(name: PAnsiChar): Pointer; stdcall; external 'opengl32.dll';

function wglCreateContext(hdc: hdc): HGLRC; stdcall; external 'opengl32.dll';

function wglDeleteContext(hglrc: hglrc): BOOL; stdcall; external 'opengl32.dll';

function wglMakeCurrent(hdc: hdc; hglrc: hglrc): BOOL; stdcall; external 'opengl32.dll';

procedure glGenTextures(n: Integer; textures: PCardinal); stdcall; external 'opengl32.dll';

procedure glDeleteTextures(n: Integer; textures: PCardinal); stdcall; external 'opengl32.dll';

procedure glBindTexture(target: Cardinal; texture: Cardinal); stdcall; external 'opengl32.dll';

procedure glTexParameteri(target: Cardinal; pname: Cardinal; param: Integer); stdcall; external 'opengl32.dll';

procedure glGetTexImage(target: Cardinal; level: Integer; format: Cardinal; type_: Cardinal; pixels: Pointer); stdcall; external 'opengl32.dll';

// glActiveTexture (OpenGL 1.3) - carried over 1:1 from uSkiaGPULiquid: on some
// Windows systems the static opengl32.dll import does NOT expose this entry
// point at load time (the DLL forwards it via the ICD, which isn't present
// until a context is current). Resolve it dynamically: first try
// wglGetProcAddress (works for GL >= 1.2 entry points once a context is
// current), then fall back to LoadLibrary+GetProcAddress on opengl32.dll
// itself (some drivers only expose it through the DLL, not through
// wglGetProcAddress).
type
  PFNGLACTIVETEXTUREPROC = procedure(texture: Cardinal); stdcall;

var
  glCreateShader: PFNGLCREATESHADERPROC;
  glShaderSource: PFNGLSHADERSOURCEPROC;
  glCompileShader: PFNGLCOMPILESHADERPROC;
  glDeleteShader: PFNGLDELETESHADERPROC;
  glGetShaderiv: PFNGLGETSHADERIVPROC;
  glGetShaderInfoLog: PFNGLGETSHADERINFOLOGPROC;
  glCreateProgram: PFNGLCREATEPROGRAMPROC;
  glAttachShader: PFNGLATTACHSHADERPROC;
  glLinkProgram: PFNGLLINKPROGRAMPROC;
  glDeleteProgram: PFNGLDELETEPROGRAMPROC;
  glGetProgramiv: PFNGLGETPROGRAMIVPROC;
  glGetProgramInfoLog: PFNGLGETPROGRAMINFOLOGPROC;
  glUseProgram: PFNGLUSEPROGRAMPROC;
  glGetUniformLocation: PFNGLGETUNIFORMLOCATIONPROC;
  glUniform1f: PFNGLUNIFORM1FPROC;
  glUniform2f: PFNGLUNIFORM2FPROC;
  glUniform3f: PFNGLUNIFORM3FPROC;
  glUniform1i: PFNGLUNIFORM1IPROC;
  glUniform1ui: PFNGLUNIFORM1UIPROC;
  glClearBufferData: PFNGLCLEARBUFFERDATAPROC;
  glDispatchCompute: PFNGLDISPATCHCOMPUTEPROC;
  glMemoryBarrier: PFNGLMEMORYBARRIERPROC;
  glGenBuffers: PFNGLGENBUFFERSPROC;
  glDeleteBuffers: PFNGLDELETEBUFFERSPROC;
  glBindBuffer: PFNGLBINDBUFFERPROC;
  glBufferData: PFNGLBUFFERDATAPROC;
  glCopyBufferSubData: PFNGLCOPYBUFFERSUBDATAPROC;
  glMapBufferRange: PFNGLMAPBUFFERRANGEPROC;
  glUnmapBuffer: PFNGLUNMAPBUFFERPROC;
  glBindBufferBase: PFNGLBINDBUFFERBASEPROC;
  glTexStorage2D: PFNGLTEXSTORAGE2DPROC;
  glBindImageTexture: PFNGLBINDIMAGETEXTUREPROC;
  glActiveTexture: PFNGLACTIVETEXTUREPROC;

{ Small math helpers (kept local to avoid depending on System.Math.Vector) }


function IsLightColor(C: TAlphaColor): Boolean;
var
  R, G, B: Integer;
begin
  R := (C shr 16) and $FF;
  G := (C shr 8) and $FF;
  B := C and $FF;
  Result := (R + G + B) > 450; // average luminance > 150
end;

function ComputeInfoRect(W, H: Single; ASideRight: Boolean): TRectF;
var
  MaxW, InfoW, InfoX: Single;
begin
  MaxW := W - SIDEBAR_WIDTH - 32;
  InfoW := MaxW;
  if InfoW > INFO_PANEL_MAX_W then
    InfoW := INFO_PANEL_MAX_W;
  if InfoW < INFO_PANEL_MIN_W then
    InfoW := INFO_PANEL_MIN_W;
  if ASideRight then
    InfoX := 8
  else
    InfoX := 8 + SIDEBAR_WIDTH + 10;
  Result := RectF(InfoX, 6, InfoX + InfoW, 6 + INFO_PANEL_H);
end;

function ClampI(Value, Lo, Hi: Integer): Integer;
begin
  if Value < Lo then
    Result := Lo
  else if Value > Hi then
    Result := Hi
  else
    Result := Value;
end;

function ClampF(Value, Lo, Hi: Single): Single;
begin
  if Value < Lo then
    Result := Lo
  else if Value > Hi then
    Result := Hi
  else
    Result := Value;
end;

function VecCross(const A, B: TVec3): TVec3;
begin
  Result.X := A.Y * B.Z - A.Z * B.Y;
  Result.Y := A.Z * B.X - A.X * B.Z;
  Result.Z := A.X * B.Y - A.Y * B.X;
end;

function VecDot(const A, B: TVec3): Single;
begin
  Result := A.X * B.X + A.Y * B.Y + A.Z * B.Z;
end;

function VecLen(const A: TVec3): Single;
begin
  Result := Sqrt(VecDot(A, A));
end;

function VecNormalize(const A: TVec3): TVec3;
var
  L: Single;
begin
  L := VecLen(A);
  if L < 0.000001 then
  begin
    Result.X := 0;
    Result.Y := 1;
    Result.Z := 0;
  end
  else
  begin
    Result.X := A.X / L;
    Result.Y := A.Y / L;
    Result.Z := A.Z / L;
  end;
end;

function CompileComputeShader(const Src: AnsiString): Cardinal;
var
  Shader: Cardinal;
  P: PAnsiChar;
  L, Ok: Integer;
  Log: array[0..2047] of AnsiChar;
begin
  Shader := glCreateShader(GL_COMPUTE_SHADER);
  P := PAnsiChar(Src);
  L := Length(Src);
  glShaderSource(Shader, 1, @P, @L);
  glCompileShader(Shader);
  glGetShaderiv(Shader, GL_COMPILE_STATUS, @Ok);
  if Ok = GL_FALSE then
  begin
    FillChar(Log, SizeOf(Log), 0);
    glGetShaderInfoLog(Shader, SizeOf(Log), nil, Log);
    glDeleteShader(Shader);
    raise Exception.Create('Compute Compile Error: ' + string(Log));
  end;
  Result := glCreateProgram();
  glAttachShader(Result, Shader);
  glLinkProgram(Result);
  glDeleteShader(Shader);
  glGetProgramiv(Result, GL_LINK_STATUS, @Ok);
  if Ok = GL_FALSE then
  begin
    FillChar(Log, SizeOf(Log), 0);
    glGetProgramInfoLog(Result, SizeOf(Log), nil, Log);
    glDeleteProgram(Result);
    raise Exception.Create('Program Link Error: ' + string(Log));
  end;
end;

{ TSkiaGPUPowder3D }

constructor TSkiaGPUPowder3D.Create(AOwner: TComponent);
begin
  inherited;
  FParamLock := TCriticalSection.Create;
  HitTest := True;
  CanFocus := True;

  FSelectedMaterial := TMaterialType.mtSand;
  FBrushRadius := 3;
  FGroundLevel := 0;
  FSidebarRight := True;
  FYaw := -0.62;
  FPitch := 0.42;
  FDist := 2.75;
  FTargetX := 0;
  FTargetY := 0;
  FTargetZ := 0;

  FVoxels[0] := 0;
  FVoxels[1] := 0;
  FPlanBuf := 0;
  FClaimBuf := 0;
  FCmdBuf := 0;
  FBlastQueue[0] := 0;
  FBlastQueue[1] := 0;
  FPickBuf := 0;
  FPickPBOs[0] := 0;
  FPickPBOs[1] := 0;
  FGridIndex := 0;
  FBlastIndex := 0;
  FFrame := 0;
  FCmdCount := 0;

  FOutputTex := 0;
  FTexWidth := 0;
  FTexHeight := 0;
  FPBOs[0] := 0;
  FPBOs[1] := 0;
  FPBOSize := 0;
  FPBOIndex := 0;
  FPBOHasData := False;

  FPickHasData := False;
  FPickIndex := 0;
  FPickMode := 0;
  FPickX := 0;
  FPickY := 0;
  FPickZ := 0;
  FPickNX := 0;
  FPickNY := 1;
  FPickNZ := 0;
  FPickGX := 0;
  FPickGZ := 0;

  FViewW := 0;
  FViewH := 0;
  FGPUFrameCount := 0;
  FOverUI := True;
  FGPULastTime := 0;
  FGPURealFPS := 0;

  // Auto-load the volcano preset so the control shows something spectacular
  // the moment it is dropped on a form with Active := True.
  FPendingPreset := 1 + Ord(TPowder3DPreset.pdVolcano);
end;

destructor TSkiaGPUPowder3D.Destroy;
begin
  // inherited first: stops the render thread before we release the GL context
  inherited;
  CleanupOffscreenGL;
  FParamLock.Free;
end;

function TSkiaGPUPowder3D.GetRealFPS: Integer;
begin
  if Active and (FGPURealFPS > 0) then
    Result := FGPURealFPS
  else
    Result := inherited RealFPS;
end;

procedure TSkiaGPUPowder3D.SetSelectedMaterial(Value: TMaterialType);
begin
  FParamLock.Acquire;
  try
    FSelectedMaterial := Value;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaGPUPowder3D.SetBrushRadius(Value: Integer);
begin
  FParamLock.Acquire;
  try
    FBrushRadius := ClampI(Value, 1, 10);
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaGPUPowder3D.SetGroundLevel(Value: Integer);
begin
  FParamLock.Acquire;
  try
    FGroundLevel := ClampI(Value, 0, GRID_Y - 1);
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaGPUPowder3D.SetSidebarRight(Value: Boolean);
begin
  FParamLock.Acquire;
  try
    FSidebarRight := Value;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaGPUPowder3D.LoadPreset(APreset: TPowder3DPreset);
begin
  FParamLock.Acquire;
  try
    FPendingPreset := 1 + Ord(APreset);
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaGPUPowder3D.ResetSimulation;
begin
  FParamLock.Acquire;
  try
    FPendingClear := True;
  finally
    FParamLock.Release;
  end;
end;

function TSkiaGPUPowder3D.GetMaterialName(MatType: TMaterialType): string;
begin
  case MatType of
    TMaterialType.mtEmpty:
      Result := 'Air';
    TMaterialType.mtSand:
      Result := 'Sand';
    TMaterialType.mtWater:
      Result := 'Water';
    TMaterialType.mtWall:
      Result := 'Wall';
    TMaterialType.mtWood:
      Result := 'Wood';
    TMaterialType.mtFire:
      Result := 'Fire';
    TMaterialType.mtPowder:
      Result := 'Gunpowder';
    TMaterialType.mtNitro:
      Result := 'Nitro';
    TMaterialType.mtGlitch:
      Result := 'Glitch';
    TMaterialType.mtTap:
      Result := 'Tap';
    TMaterialType.mtEraser:
      Result := 'Eraser';
    TMaterialType.mtOil:
      Result := 'Oil';
    TMaterialType.mtLava:
      Result := 'Lava';
    TMaterialType.mtSteam:
      Result := 'Steam';
    TMaterialType.mtAcid:
      Result := 'Acid';
    TMaterialType.mtSalt:
      Result := 'Salt';
    TMaterialType.mtPlant:
      Result := 'Plant';
    TMaterialType.mtIce:
      Result := 'Ice';
  else
    Result := 'Unknown';
  end;
end;

function TSkiaGPUPowder3D.InitOffscreenGL: Boolean;
var
  PFD: TPixelFormatDescriptor;
  PF: Integer;
  TempCtx: hglrc;
  wglCreateContextAttribsARB: PFNWGLCREATECONTEXTATTRIBSARBPROC;
  ZeroVal: Cardinal;
begin
  if FGLInitialized then
    Exit(True);
  if FGLFailed then
    Exit(False);
  try
    FDummyWnd := CreateWindowEx(0, 'STATIC', 'SkiaGLPowder3DDummy', WS_POPUP, 0, 0, 16, 16, 0, 0, HInstance, nil);
    if FDummyWnd = 0 then
      raise Exception.Create('CreateWindowEx failed');
    FDummyDC := GetDC(FDummyWnd);
    FillChar(PFD, SizeOf(PFD), 0);
    PFD.nSize := SizeOf(PFD);
    PFD.nVersion := 1;
    PFD.dwFlags := PFD_DRAW_TO_WINDOW or PFD_SUPPORT_OPENGL or PFD_DOUBLEBUFFER;
    PFD.iPixelType := PFD_TYPE_RGBA;
    PFD.cColorBits := 32;
    PF := ChoosePixelFormat(FDummyDC, @PFD);
    SetPixelFormat(FDummyDC, PF, @PFD);
    TempCtx := wglCreateContext(FDummyDC);
    wglMakeCurrent(FDummyDC, TempCtx);
    wglCreateContextAttribsARB := wglGetProcAddress('wglCreateContextAttribsARB');
    if Assigned(wglCreateContextAttribsARB) then
    begin
      FGLContext := wglCreateContextAttribsARB(FDummyDC, 0, @GL43_ATTRIBS);
      wglMakeCurrent(0, 0);
      wglDeleteContext(TempCtx);
      wglMakeCurrent(FDummyDC, FGLContext);
    end
    else
      FGLContext := TempCtx;
    glCreateShader := wglGetProcAddress('glCreateShader');
    glShaderSource := wglGetProcAddress('glShaderSource');
    glCompileShader := wglGetProcAddress('glCompileShader');
    glDeleteShader := wglGetProcAddress('glDeleteShader');
    glGetShaderiv := wglGetProcAddress('glGetShaderiv');
    glGetShaderInfoLog := wglGetProcAddress('glGetShaderInfoLog');
    glCreateProgram := wglGetProcAddress('glCreateProgram');
    glAttachShader := wglGetProcAddress('glAttachShader');
    glLinkProgram := wglGetProcAddress('glLinkProgram');
    glDeleteProgram := wglGetProcAddress('glDeleteProgram');
    glGetProgramiv := wglGetProcAddress('glGetProgramiv');
    glGetProgramInfoLog := wglGetProcAddress('glGetProgramInfoLog');
    glUseProgram := wglGetProcAddress('glUseProgram');
    glGetUniformLocation := wglGetProcAddress('glGetUniformLocation');
    glUniform1f := wglGetProcAddress('glUniform1f');
    glUniform2f := wglGetProcAddress('glUniform2f');
    glUniform3f := wglGetProcAddress('glUniform3f');
    glUniform1i := wglGetProcAddress('glUniform1i');
    glUniform1ui := wglGetProcAddress('glUniform1ui');
    glClearBufferData := wglGetProcAddress('glClearBufferData');
    glDispatchCompute := wglGetProcAddress('glDispatchCompute');
    glMemoryBarrier := wglGetProcAddress('glMemoryBarrier');
    glGenBuffers := wglGetProcAddress('glGenBuffers');
    glDeleteBuffers := wglGetProcAddress('glDeleteBuffers');
    glBindBuffer := wglGetProcAddress('glBindBuffer');
    glBufferData := wglGetProcAddress('glBufferData');
    glCopyBufferSubData := wglGetProcAddress('glCopyBufferSubData');
    glMapBufferRange := wglGetProcAddress('glMapBufferRange');
    glUnmapBuffer := wglGetProcAddress('glUnmapBuffer');
    glBindBufferBase := wglGetProcAddress('glBindBufferBase');
    glTexStorage2D := wglGetProcAddress('glTexStorage2D');
    glBindImageTexture := wglGetProcAddress('glBindImageTexture');
    // glActiveTexture (GL 1.3): try wglGetProcAddress first; some drivers only
    // expose it via the opengl32.dll export table, so fall back to
    // LoadLibrary+GetProcAddress if wglGetProcAddress returns nil.
    glActiveTexture := wglGetProcAddress('glActiveTexture');
    if not Assigned(glActiveTexture) then
      glActiveTexture := GetProcAddress(LoadLibrary('opengl32.dll'), 'glActiveTexture');
    if not Assigned(glDispatchCompute) or not Assigned(glBindImageTexture) then
      raise Exception.Create('OpenGL 4.3 Compute Shader nicht unterstuetzt');
    if not Assigned(glMapBufferRange) or not Assigned(glUnmapBuffer) then
      raise Exception.Create('OpenGL PBO (glMapBufferRange) nicht unterstuetzt');
    if not Assigned(glActiveTexture) then
      raise Exception.Create('glActiveTexture nicht unterstuetzt (OpenGL 1.3 erforderlich)');
    if not Assigned(glUniform1ui) then
      raise Exception.Create('glUniform1ui nicht unterstuetzt (OpenGL 3.0 erforderlich)');
    if not Assigned(glClearBufferData) then
      raise Exception.Create('glClearBufferData nicht unterstuetzt (OpenGL 4.3 erforderlich)');
    if not Assigned(glCopyBufferSubData) then
      raise Exception.Create('glCopyBufferSubData nicht unterstuetzt (OpenGL 3.1 erforderlich)');

    // ---- Compile the five compute passes ---------------------------------
    FCmdProgram := CompileComputeShader(SRC_COMMANDS);
    FDetonateProgram := CompileComputeShader(SRC_DETONATE);
    FPlanProgram := CompileComputeShader(SRC_PLAN);
    FPhysProgram := CompileComputeShader(SRC_PHYSICS);
    FRenderProgram := CompileComputeShader(SRC_RENDER);
    FLocCmd_Frame := glGetUniformLocation(FCmdProgram, 'uFrame');
    FLocCmd_Count := glGetUniformLocation(FCmdProgram, 'uCmdCount');
    FLocDet_Frame := glGetUniformLocation(FDetonateProgram, 'uFrame');
    FLocPlan_Frame := glGetUniformLocation(FPlanProgram, 'uFrame');
    FLocPhys_Frame := glGetUniformLocation(FPhysProgram, 'uFrame');
    FLocR_Res := glGetUniformLocation(FRenderProgram, 'uRes');
    FLocR_CamPos := glGetUniformLocation(FRenderProgram, 'uCamPos');
    FLocR_CamFwd := glGetUniformLocation(FRenderProgram, 'uCamFwd');
    FLocR_CamRight := glGetUniformLocation(FRenderProgram, 'uCamRight');
    FLocR_CamUp := glGetUniformLocation(FRenderProgram, 'uCamUp');
    FLocR_TanFov := glGetUniformLocation(FRenderProgram, 'uTanFov');
    FLocR_Time := glGetUniformLocation(FRenderProgram, 'uTime');
    FLocR_GroundY := glGetUniformLocation(FRenderProgram, 'uGroundY');
    FLocR_MousePix := glGetUniformLocation(FRenderProgram, 'uMousePix');
    FLocR_PickActive := glGetUniformLocation(FRenderProgram, 'uPickActive');
    FLocR_CursorPos := glGetUniformLocation(FRenderProgram, 'uCursorPos');
    FLocR_CursorRadius := glGetUniformLocation(FRenderProgram, 'uCursorRadius');
    FLocR_CursorVisible := glGetUniformLocation(FRenderProgram, 'uCursorVisible');

    // ---- Create the GPU buffers -------------------------------------------
    // Ping-pong voxel SSBOs: one uint32 per voxel, zeroed = MAT_EMPTY.
    ZeroVal := 0;
    CreateZeroSSBO(FVoxels[0], NativeInt(GRID_VOXELS) * 4, ZeroVal);
    CreateZeroSSBO(FVoxels[1], NativeInt(GRID_VOXELS) * 4, ZeroVal);
    CreateZeroSSBO(FPlanBuf, NativeInt(GRID_VOXELS) * 4, ZeroVal);
    CreateZeroSSBO(FClaimBuf, NativeInt(GRID_VOXELS) * 4, CLAIM_NONE_VALUE);
    CreateZeroSSBO(FBlastQueue[0], BLAST_QUEUE_UINTS * 4, ZeroVal);
    CreateZeroSSBO(FBlastQueue[1], BLAST_QUEUE_UINTS * 4, ZeroVal);
    CreateZeroSSBO(FPickBuf, PICK_DATA_BYTES, ZeroVal);

    // Command upload buffer (CPU writes, GPU reads)
    glGenBuffers(1, @FCmdBuf);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FCmdBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(MAX_COMMANDS * CMD_FIELD_COUNT * 4), nil, GL_DYNAMIC_COPY);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);

    // Pick readback PBO ping-pong (tiny 32-byte transfers)
    glGenBuffers(2, @FPickPBOs[0]);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FPickPBOs[0]);
    glBufferData(GL_PIXEL_PACK_BUFFER, PICK_DATA_BYTES, nil, GL_STREAM_READ);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FPickPBOs[1]);
    glBufferData(GL_PIXEL_PACK_BUFFER, PICK_DATA_BYTES, nil, GL_STREAM_READ);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);

    FGLInitialized := True;
    Result := True;
  except
    on E: Exception do
    begin
      FErrorMsg := E.Message;
      FGLFailed := True;
      Result := False;
    end;
  end;
end;

procedure TSkiaGPUPowder3D.CreateZeroSSBO(var Buf: Cardinal; SizeBytes: NativeInt; ClearValue: Cardinal);
begin
  glGenBuffers(1, @Buf);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, Buf);
  glBufferData(GL_SHADER_STORAGE_BUFFER, SizeBytes, nil, GL_DYNAMIC_COPY);
  // Zero-CPU initialization on the GPU (same trick as the particle seeding
  // in uSkiaGPULiquid): milliseconds even for multi-megabyte buffers.
  glClearBufferData(GL_SHADER_STORAGE_BUFFER, GL_R32UI, GL_RED_INTEGER, GL_UNSIGNED_INT, @ClearValue);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;

procedure TSkiaGPUPowder3D.CleanupOffscreenGL;
begin
  if FGLContext <> 0 then
  begin
    wglMakeCurrent(FDummyDC, FGLContext);
    if FCmdProgram <> 0 then
      glDeleteProgram(FCmdProgram);
    if FDetonateProgram <> 0 then
      glDeleteProgram(FDetonateProgram);
    if FPlanProgram <> 0 then
      glDeleteProgram(FPlanProgram);
    if FPhysProgram <> 0 then
      glDeleteProgram(FPhysProgram);
    if FRenderProgram <> 0 then
      glDeleteProgram(FRenderProgram);
    if FVoxels[0] <> 0 then
      glDeleteBuffers(1, @FVoxels[0]);
    if FVoxels[1] <> 0 then
      glDeleteBuffers(1, @FVoxels[1]);
    if FPlanBuf <> 0 then
      glDeleteBuffers(1, @FPlanBuf);
    if FClaimBuf <> 0 then
      glDeleteBuffers(1, @FClaimBuf);
    if FCmdBuf <> 0 then
      glDeleteBuffers(1, @FCmdBuf);
    if (FBlastQueue[0] <> 0) or (FBlastQueue[1] <> 0) then
      glDeleteBuffers(2, @FBlastQueue[0]);
    if FPickBuf <> 0 then
      glDeleteBuffers(1, @FPickBuf);
    if (FPickPBOs[0] <> 0) or (FPickPBOs[1] <> 0) then
      glDeleteBuffers(2, @FPickPBOs[0]);
    if (FPBOs[0] <> 0) or (FPBOs[1] <> 0) then
      glDeleteBuffers(2, @FPBOs[0]);
    if FOutputTex <> 0 then
      glDeleteTextures(1, @FOutputTex);
    wglMakeCurrent(0, 0);
    wglDeleteContext(FGLContext);
    FGLContext := 0;
  end;
  if (FDummyWnd <> 0) and (FDummyDC <> 0) then
    ReleaseDC(FDummyWnd, FDummyDC);
  if FDummyWnd <> 0 then
    DestroyWindow(FDummyWnd);
  FDummyWnd := 0;
  FDummyDC := 0;
  FGLInitialized := False;
end;

procedure TSkiaGPUPowder3D.EnsureOutputTexture(W, H: Integer);
var
  NewSize: NativeInt;
  I: Integer;
begin
  if (FOutputTex <> 0) and (FTexWidth = W) and (FTexHeight = H) then
    Exit;
  if FOutputTex <> 0 then
    glDeleteTextures(1, @FOutputTex);
  FTexWidth := W;
  FTexHeight := H;
  SetLength(FPixelBuffer, W * H * 4);
  FillChar(Pointer(FPixelBuffer)^, Length(FPixelBuffer), 0);
  glGenTextures(1, @FOutputTex);
  glBindTexture(GL_TEXTURE_2D, FOutputTex);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, W, H);
  glBindTexture(GL_TEXTURE_2D, 0);

  // (Re)create the two PBOs used for the async glGetTexImage readback -
  // identical to uSkiaGPULiquid. The first frame shows the zeroed CPU
  // buffer while the first PBO transfer is still in flight.
  for I := 0 to 1 do
    if FPBOs[I] <> 0 then
      glDeleteBuffers(1, @FPBOs[I]);
  FPBOs[0] := 0;
  FPBOs[1] := 0;
  glGenBuffers(2, @FPBOs[0]);
  NewSize := NativeInt(W) * NativeInt(H) * 4;
  FPBOSize := NewSize;
  for I := 0 to 1 do
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FPBOs[I]);
    glBufferData(GL_PIXEL_PACK_BUFFER, NewSize, nil, GL_STREAM_READ);
  end;
  glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  FPBOIndex := 0;
  FPBOHasData := False;
end;

{ =============================================================================
  COMMAND LIST (worker thread only)
  Commands are 8 uints each - see SRC_COMMANDS for the encoding. The list is
  rebuilt every frame from the pending actions + the current brush stroke.
============================================================================= }

procedure TSkiaGPUPowder3D.AddCmd(const Fields: array of Cardinal);
var
  I: Integer;
begin
  if FCmdCount >= MAX_COMMANDS then
    Exit;
  for I := 0 to High(Fields) do
    FCmdData[FCmdCount * CMD_FIELD_COUNT + I] := Fields[I];
  Inc(FCmdCount);
end;

procedure TSkiaGPUPowder3D.AddClearCmd;
begin
  AddCmd([CMD_CLEAR, 0, 0, 0, 0, 0, 0, 0]);
end;

procedure TSkiaGPUPowder3D.AddSphereCmd(AX, AY, AZ, ARadius: Integer; AMat: TMaterialType; AScatter: Boolean);
var
  Flags: Cardinal;
begin
  if AScatter then
    Flags := 1
  else
    Flags := 0;
  AddCmd([CMD_SPHERE, Cardinal(AX), Cardinal(AY), Cardinal(AZ),
    Cardinal(Round(ARadius * 4)), Flags, 0, Cardinal(Ord(AMat))]);
end;

procedure TSkiaGPUPowder3D.AddBoxCmd(AX0, AX1, AY0, AY1, AZ0, AZ1: Integer; AMat: TMaterialType);
begin
  AddCmd([CMD_BOX, Cardinal(AX0), Cardinal(AX1), Cardinal(AY0), Cardinal(AY1),
    Cardinal(AZ0), Cardinal(AZ1), Cardinal(Ord(AMat))]);
end;

procedure TSkiaGPUPowder3D.AddShellCmd(ACX, ACZ, AY0, AY1: Integer; AOuter, AInner: Single; AMat: TMaterialType);
begin
  AddCmd([CMD_SHELL, Cardinal(ACX), Cardinal(ACZ), Cardinal(AY0), Cardinal(AY1),
    Cardinal(Round(AOuter * 4)), Cardinal(Round(AInner * 4)), Cardinal(Ord(AMat))]);
end;

procedure TSkiaGPUPowder3D.BuildPresetCommands(APreset: Integer);
var
  I, Y: Integer;
  R: Single;
begin
  AddClearCmd;
  case APreset of
    1:
    begin
      // ---- 3D volcano with a lava lake in the crater ---------------------
      // Wide stone base plateau
      AddShellCmd(48, 48, 0, 5, 44, 0, TMaterialType.mtWall);
      // Cone that narrows with height, hollow crater tube inside
      for I := 0 to 9 do
      begin
        Y := 6 + I * 4;
        R := 40.0 - (Y - 6) * 0.875;
        AddShellCmd(48, 48, Y, Y + 3, R, Max(0.0, R - 5.0), TMaterialType.mtWall);
      end;
      // Glowing lava lake in the crater + fire sparks above the vent
      AddSphereCmd(48, 40, 48, 6, TMaterialType.mtLava, False);
      AddSphereCmd(48, 44, 48, 2, TMaterialType.mtFire, True);
      // Side lava lake + water pool at the base (steam action guaranteed)
      AddSphereCmd(74, 1, 22, 5, TMaterialType.mtLava, False);
      AddSphereCmd(20, 2, 70, 5, TMaterialType.mtWater, False);
      // Sand ring around the foot of the volcano
      AddShellCmd(48, 48, 0, 3, 46, 41, TMaterialType.mtSand);
    end;
    2:
    begin
      // ---- Waterfall terraces --------------------------------------------
      // MASSIVE terraces: every platform is a full-height body from the
      // ground plate to its top surface (no floating slabs, nothing to
      // collapse) - the waterfall pours down the stepped solid stairs.
      AddBoxCmd(12, 84, 0, 3, 12, 84, TMaterialType.mtWall);
      AddBoxCmd(12, 84, 3, 13, 12, 84, TMaterialType.mtWall);
      AddBoxCmd(12, 42, 13, 23, 12, 42, TMaterialType.mtWall);
      AddBoxCmd(28, 58, 23, 33, 28, 58, TMaterialType.mtWall);
      AddBoxCmd(44, 74, 33, 43, 44, 74, TMaterialType.mtWall);
      AddBoxCmd(60, 84, 43, 45, 60, 84, TMaterialType.mtWall);
      // Endless water source: the tap learns "water" from its neighbour
      // and keeps cloning it - a permanent waterfall down the terraces.
      AddSphereCmd(72, 45, 72, 2, TMaterialType.mtTap, False);
      AddSphereCmd(72, 43, 72, 2, TMaterialType.mtWater, False);
      // Pools on the terraces + plants + a sand patch
      AddSphereCmd(35, 15, 35, 5, TMaterialType.mtWater, False);
      AddSphereCmd(19, 5, 19, 5, TMaterialType.mtWater, False);
      AddSphereCmd(64, 16, 34, 3, TMaterialType.mtPlant, False);
      AddSphereCmd(30, 26, 50, 3, TMaterialType.mtPlant, False);
      AddSphereCmd(50, 5, 20, 6, TMaterialType.mtSand, True);
    end;
    3:
    begin
      // ---- 3D glitch cube ------------------------------------------------
      AddBoxCmd(30, 66, 12, 48, 30, 66, TMaterialType.mtGlitch);
      // Nitro charge on top + the spark that sets it off (chain reaction
      // shatters the corrupted cube - glitch integrity is zero).
      AddSphereCmd(48, 50, 48, 3, TMaterialType.mtNitro, False);
      AddSphereCmd(48, 52, 48, 1, TMaterialType.mtFire, False);
      // Gunpowder piles on the cube roof
      AddSphereCmd(36, 50, 36, 3, TMaterialType.mtPowder, False);
      AddSphereCmd(60, 50, 60, 3, TMaterialType.mtPowder, False);
      // Water pool at the base for steam when debris rains into it
      AddSphereCmd(48, 4, 48, 8, TMaterialType.mtWater, False);
    end;
  end;
end;

procedure TSkiaGPUPowder3D.BuildCommands;
var
  CX, CY, CZ: Integer;
  Painting, Scatter: Boolean;
  Mat: TMaterialType;
  BR, GL: Integer;
begin
  FCmdCount := 0;
  FParamLock.Acquire;
  try
    if FPendingClear then
    begin
      AddClearCmd;
      FPendingClear := False;
    end;
    if FPendingPreset > 0 then
    begin
      BuildPresetCommands(FPendingPreset);
      FPendingPreset := 0;
    end;
    Mat := FSelectedMaterial;
    BR := FBrushRadius;
    GL := FGroundLevel;
    // Painting requires a held left button + the cursor inside the viewport
    Painting := (FPainting and (not FOverUI) and (FPickMode > 0));
  finally
    FParamLock.Release;
  end;
  if Painting and ComputePaintCenter(Mat, GL, CX, CY, CZ) then
  begin
    // Dynamic materials spray with the scattered airbrush flag, solids and
    // the eraser paint continuously (2D behaviour).
    case Mat of
      TMaterialType.mtSand, TMaterialType.mtSalt, TMaterialType.mtPowder,
      TMaterialType.mtWater, TMaterialType.mtOil, TMaterialType.mtLava,
      TMaterialType.mtAcid, TMaterialType.mtNitro, TMaterialType.mtFire,
      TMaterialType.mtSteam:
        Scatter := True;
    else
      Scatter := False;
    end;
    AddSphereCmd(CX, CY, CZ, BR, Mat, Scatter);
  end;
end;

{ =============================================================================
  MOUSE PICK + ORBIT CAMERA
============================================================================= }

procedure TSkiaGPUPowder3D.UpdatePickFromData;
var
  Idx, Mode: Integer;
begin
  FPickMode := 0;
  Mode := Trunc(FPickData[0]);
  if Mode = 1 then
  begin
    // Exact 3D-DDA voxel hit (written by the RENDER pass)
    Idx := Trunc(FPickData[1]);
    if (Idx >= 0) and (Idx < GRID_VOXELS) then
    begin
      FPickX := Idx mod GRID_X;
      FPickY := (Idx div GRID_X) mod GRID_Y;
      FPickZ := Idx div (GRID_X * GRID_Y);
      FPickNX := FPickData[5];
      FPickNY := FPickData[6];
      FPickNZ := FPickData[7];
      FPickMode := 1;
    end;
  end
  else if Mode = 2 then
  begin
    // Ground plane fallback (empty box): world hit -> grid column
    FPickGX := ClampI(Trunc((FPickData[2] - BOX_MIN_X) / VOXEL_WORLD), 0, GRID_X - 1);
    FPickGZ := ClampI(Trunc((FPickData[4] - BOX_MIN_Z) / VOXEL_WORLD), 0, GRID_Z - 1);
    FPickMode := 2;
  end;
end;

function TSkiaGPUPowder3D.ComputePaintCenter(AMat: TMaterialType; ALevel: Integer; out CX, CY, CZ: Integer): Boolean;
begin
  Result := False;
  if FPickMode = 1 then
  begin
    if AMat = TMaterialType.mtEraser then
    begin
      // The eraser eats the surface itself, everything else is painted
      // one step in front of it (along the DDA face normal).
      CX := FPickX;
      CY := FPickY;
      CZ := FPickZ;
    end
    else
    begin
      CX := FPickX + Round(FPickNX);
      CY := FPickY + Round(FPickNY);
      CZ := FPickZ + Round(FPickNZ);
    end;
    Result := True;
  end
  else if FPickMode = 2 then
  begin
    CX := FPickGX;
    CY := ALevel;
    CZ := FPickGZ;
    Result := True;
  end;
  if Result then
  begin
    CX := ClampI(CX, 0, GRID_X - 1);
    CY := ClampI(CY, 0, GRID_Y - 1);
    CZ := ClampI(CZ, 0, GRID_Z - 1);
  end;
end;

procedure TSkiaGPUPowder3D.ComputeCamera(out Eye, Fwd, Right, Up: TVec3);
const
  WORLD_UP: TVec3 = (X: 0.0; Y: 1.0; Z: 0.0);
var
  HorizR: Single;
begin
  // Spherical orbit around the pannable camera target (FTargetX/Y/Z)
  HorizR := FDist * Cos(FPitch);
  Eye.X := FTargetX + HorizR * Sin(FYaw);
  Eye.Y := FTargetY + FDist * Sin(FPitch);
  Eye.Z := FTargetZ + HorizR * Cos(FYaw);
  // eye -> target
  Fwd.X := FTargetX - Eye.X;
  Fwd.Y := FTargetY - Eye.Y;
  Fwd.Z := FTargetZ - Eye.Z;
  Fwd := VecNormalize(Fwd);
  Right := VecNormalize(VecCross(Fwd, WORLD_UP));
  Up := VecCross(Right, Fwd);
end;

{ =============================================================================
  GPU FRAME PIPELINE
  COMMANDS -> DETONATE -> PLAN -> PHYSICS (ping-pong) -> RENDER -> readback
============================================================================= }

procedure TSkiaGPUPowder3D.DispatchPowder3D(const ATime, ADeltaTime: Double; ViewW, ViewH, SimW, SimH: Integer);
var
  Mapped: Pointer;
  ZeroVal, ClaimNoneVal: Cardinal;
  WritePBO: Cardinal;
  Eye, Fwd, Right, UpV: TVec3;
  TanY, MX, MY: Single;
  PickX, PickY, PickActive, CursorVis: Integer;
  CX, CY, CZ: Integer;
  CurWX, CurWY, CurWZ, CurR: Single;
  TB: TPowderToolbar;
  BR, GL: Integer;
  MatC: TMaterialType;
  InfoRect: TRectF;
  SideLocal: Boolean;
begin
  wglMakeCurrent(FDummyDC, FGLContext);
  EnsureOutputTexture(SimW, SimH);

  // ---- Async readback of the PREVIOUS frame's image PBO -------------------
  if FPBOHasData then
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FPBOs[FPBOIndex xor 1]);
    Mapped := glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, FPBOSize, GL_MAP_READ_BIT);
    if Mapped <> nil then
    begin
      System.Move(Mapped^, Pointer(FPixelBuffer)^, FPBOSize);
      glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
    end;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
  end;

  // ---- Async readback of the PREVIOUS frame's mouse pick ------------------
  if FPickHasData then
  begin
    glBindBuffer(GL_PIXEL_PACK_BUFFER, FPickPBOs[FPickIndex xor 1]);
    Mapped := glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, PICK_DATA_BYTES, GL_MAP_READ_BIT);
    if Mapped <> nil then
    begin
      System.Move(Mapped^, FPickData[0], PICK_DATA_BYTES);
      glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
    end;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    UpdatePickFromData;
  end;

  // ---- Build + upload this frame's command list ----------------------------
  BuildCommands;
  if FCmdCount > 0 then
  begin
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, FCmdBuf);
    glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(MAX_COMMANDS * CMD_FIELD_COUNT * 4), @FCmdData[0], GL_DYNAMIC_COPY);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
  end;

  // ---- Clear the claim buffer + the blast queue being written this frame ---
  ClaimNoneVal := CLAIM_NONE_VALUE;
  ZeroVal := 0;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FClaimBuf);
  glClearBufferData(GL_SHADER_STORAGE_BUFFER, GL_R32UI, GL_RED_INTEGER, GL_UNSIGNED_INT, @ClaimNoneVal);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBlastQueue[FBlastIndex xor 1]);
  glClearBufferData(GL_SHADER_STORAGE_BUFFER, GL_R32UI, GL_RED_INTEGER, GL_UNSIGNED_INT, @ZeroVal);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);

  // ---- Bind all SSBOs (0 = current grid, 1 = next grid, ...) ---------------
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FVoxels[FGridIndex xor 1]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 2, FPlanBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 3, FClaimBuf);
  if FCmdCount > 0 then
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 4, FCmdBuf);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 5, FBlastQueue[FBlastIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 6, FBlastQueue[FBlastIndex xor 1]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 7, FPickBuf);

  // ---- 1. COMMANDS pass ----------------------------------------------------
  if FCmdCount > 0 then
  begin
    glUseProgram(FCmdProgram);
    glUniform1ui(FLocCmd_Frame, FFrame);
    glUniform1i(FLocCmd_Count, FCmdCount);
    glDispatchCompute(WORKGROUPS_X, WORKGROUPS_Y, WORKGROUPS_Z);
    glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
  end;

  // ---- 2. DETONATE pass ----------------------------------------------------
  glUseProgram(FDetonateProgram);
  glUniform1ui(FLocDet_Frame, FFrame);
  glDispatchCompute(WORKGROUPS_X, WORKGROUPS_Y, WORKGROUPS_Z);
  glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);

  // ---- 3. PLAN pass (movement intents + atomic claims) ---------------------
  glUseProgram(FPlanProgram);
  glUniform1ui(FLocPlan_Frame, FFrame);
  glDispatchCompute(WORKGROUPS_X, WORKGROUPS_Y, WORKGROUPS_Z);
  glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);

  // ---- 4. PHYSICS pass (resolves claims into the NEXT grid) ----------------
  glUseProgram(FPhysProgram);
  glUniform1ui(FLocPhys_Frame, FFrame);
  glDispatchCompute(WORKGROUPS_X, WORKGROUPS_Y, WORKGROUPS_Z);
  glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);

  // Ping-pong the voxel grids and the blast queues: the freshly written
  // buffers become "current" for the RENDER pass and the next frame.
  FGridIndex := FGridIndex xor 1;
  FBlastIndex := FBlastIndex xor 1;
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, FVoxels[FGridIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, FVoxels[FGridIndex xor 1]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 5, FBlastQueue[FBlastIndex]);
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 6, FBlastQueue[FBlastIndex xor 1]);

  // ---- 5. RENDER pass (per-pixel 3D DDA raymarch) ---------------------------
  ComputeCamera(Eye, Fwd, Right, UpV);
  TanY := Tan(CAMERA_FOV_Y * 0.5);
  TB := ComputeToolbar(ViewW, ViewH);
  FParamLock.Acquire;
  try
    MX := FMousePos.X;
    MY := FMousePos.Y;
    BR := FBrushRadius;
    GL := FGroundLevel;
    MatC := FSelectedMaterial;
    SideLocal := FSidebarRight;
  finally
    FParamLock.Release;
  end;
  InfoRect := ComputeInfoRect(ViewW, ViewH, SideLocal);
  FOverUI := (MX < 0) or (MY < 0) or (MX > ViewW) or (MY > ViewH)
    or TB.BarRect.Contains(PointF(MX, MY))
    or InfoRect.Contains(PointF(MX, MY));
  // Mouse position in simulation pixels (exact pick pixel)
  PickX := ClampI(Trunc(MX * SimW / Max(ViewW, 1)), 0, SimW - 1);
  PickY := ClampI(Trunc(MY * SimH / Max(ViewH, 1)), 0, SimH - 1);
  // Picking is active while the cursor is over the 3D area (not the toolbar)
  if not FOverUI then
    PickActive := 1
  else
    PickActive := 0;
  // 3D cursor preview sphere at the paint centre
  CursorVis := 0;
  CurWX := 0;
  CurWY := 0;
  CurWZ := 0;
  CurR := (BR + 0.35) * VOXEL_WORLD;
  if (PickActive = 1) and ComputePaintCenter(MatC, GL, CX, CY, CZ) then
  begin
    CursorVis := 1;
    CurWX := BOX_MIN_X + (CX + 0.5) * VOXEL_WORLD;
    CurWY := BOX_MIN_Y + (CY + 0.5) * VOXEL_WORLD;
    CurWZ := BOX_MIN_Z + (CZ + 0.5) * VOXEL_WORLD;
  end;

  glUseProgram(FRenderProgram);
  glBindImageTexture(0, FOutputTex, 0, 0, 0, GL_WRITE_ONLY, GL_RGBA8);
  glUniform2f(FLocR_Res, SimW, SimH);
  glUniform3f(FLocR_CamPos, Eye.X, Eye.Y, Eye.Z);
  glUniform3f(FLocR_CamFwd, Fwd.X, Fwd.Y, Fwd.Z);
  glUniform3f(FLocR_CamRight, Right.X, Right.Y, Right.Z);
  glUniform3f(FLocR_CamUp, UpV.X, UpV.Y, UpV.Z);
  glUniform2f(FLocR_TanFov, TanY * SimW / Max(SimH, 1), TanY);
  glUniform1f(FLocR_Time, ATime);
  glUniform1i(FLocR_GroundY, GL);
  glUniform2f(FLocR_MousePix, PickX, PickY);
  glUniform1i(FLocR_PickActive, PickActive);
  glUniform3f(FLocR_CursorPos, CurWX, CurWY, CurWZ);
  glUniform1f(FLocR_CursorRadius, CurR);
  glUniform1i(FLocR_CursorVisible, CursorVis);
  glDispatchCompute((SimW + 15) div 16, (SimH + 15) div 16, 1);
  glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT or GL_SHADER_STORAGE_BARRIER_BIT or GL_TEXTURE_FETCH_BARRIER_BIT);

  // ---- Queue the pick readback into a PBO -----------------------------------
  glBindBuffer(GL_COPY_READ_BUFFER, FPickBuf);
  glBindBuffer(GL_COPY_WRITE_BUFFER, FPickPBOs[FPickIndex]);
  glCopyBufferSubData(GL_COPY_READ_BUFFER, GL_COPY_WRITE_BUFFER, 0, 0, PICK_DATA_BYTES);
  glBindBuffer(GL_COPY_READ_BUFFER, 0);
  glBindBuffer(GL_COPY_WRITE_BUFFER, 0);
  FPickHasData := True;
  FPickIndex := FPickIndex xor 1;

  // ---- Issue async glGetTexImage into the WRITE PBO (liquid pattern) --------
  WritePBO := FPBOs[FPBOIndex];
  glBindBuffer(GL_PIXEL_PACK_BUFFER, WritePBO);
  glBindTexture(GL_TEXTURE_2D, FOutputTex);
  glGetTexImage(GL_TEXTURE_2D, 0, GL_BGRA, GL_UNSIGNED_BYTE, nil);
  glBindTexture(GL_TEXTURE_2D, 0);
  glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);

  FPBOIndex := FPBOIndex xor 1;
  FPBOHasData := True;
  Inc(FFrame);
  glUseProgram(0);
end;

{ =============================================================================
  TOOLBAR LAYOUT + HIT-TESTING
  ComputeToolbar is a pure function of (W, H) so the main thread (mouse
  hit-testing) and the worker thread (drawing) always agree on the layout.
============================================================================= }

function TSkiaGPUPowder3D.ComputeToolbar(W, H: Single): TPowderToolbar;
const
  MARGIN = 8.0;
  GAP = 3.0;
  DOCK_H = 26.0;
  INNER_PAD = 6.0;
  BRUSH_BTN_W = 26.0;
var
  Side: Boolean;
  ContentX, ContentW, Y, RowH, AvailH, X: Single;
  I: Integer;
  procedure AddButton(AKind: TPowderButtonKind; AID: Integer; const R: TRectF);
  begin
    if Result.Count > High(Result.Buttons) then
      Exit;
    Result.Buttons[Result.Count].Kind := AKind;
    Result.Buttons[Result.Count].ID := AID;
    Result.Buttons[Result.Count].Rect := R;
    Result.Count := Result.Count + 1;
  end;
begin
  Result.Count := 0;
  Result.ShowLabels := True;
  Result.BarRect := RectF(0, 0, 0, 0);
  if (W < 320) or (H < 200) then
    Exit;

  FParamLock.Acquire;
  try
    Side := FSidebarRight;
  finally
    FParamLock.Release;
  end;

  if Side then
    Result.BarRect := RectF(W - SIDEBAR_WIDTH - MARGIN, MARGIN,
      W - MARGIN, H - MARGIN)
  else
    Result.BarRect := RectF(MARGIN, MARGIN,
      MARGIN + SIDEBAR_WIDTH, H - MARGIN);

  ContentX := Result.BarRect.Left + INNER_PAD;
  ContentW := Result.BarRect.Width - 2 * INNER_PAD;
  Y := Result.BarRect.Top + INNER_PAD;

  // Adaptive row height: 24 rows (1 dock + 18 mats + 1 brush + 1 reset + 3 presets)
  AvailH := Result.BarRect.Height - 2 * INNER_PAD;
  RowH := (AvailH - 23 * GAP) / 24.0;
  if RowH > 26 then
    RowH := 26;
  if RowH < 14 then
    RowH := 14;

  // Row 1: Dock switch button
  AddButton(TPowderButtonKind.bkDock, BTN_DOCK_SWITCH,
    RectF(ContentX, Y, ContentX + ContentW, Y + DOCK_H));
  Y := Y + DOCK_H + GAP;

  // Rows 2..19: 18 materials vertically stacked
  for I := 0 to 17 do
  begin
    AddButton(TPowderButtonKind.bkMaterial, I,
      RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
  end;

  Y := Y + 4; // extra gap before brush row

  // Brush row: [-]  [Brush: N]  [+]
  AddButton(TPowderButtonKind.bkBrushMinus, BTN_BRUSH_MINUS,
    RectF(ContentX, Y, ContentX + BRUSH_BTN_W, Y + RowH));
  AddButton(TPowderButtonKind.bkBrushPlus, BTN_BRUSH_PLUS,
    RectF(ContentX + ContentW - BRUSH_BTN_W, Y,
      ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;

  // Reset
  AddButton(TPowderButtonKind.bkReset, BTN_RESET,
    RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
  Y := Y + RowH + GAP;

  // 3 Presets
  for I := 0 to 2 do
  begin
    AddButton(TPowderButtonKind.bkPreset, BTN_PRESET_FIRST + I,
      RectF(ContentX, Y, ContentX + ContentW, Y + RowH));
    Y := Y + RowH + GAP;
  end;
end;

function TSkiaGPUPowder3D.HitTestToolbar(X, Y, W, H: Single): Integer;
var
  TB: TPowderToolbar;
  I: Integer;
begin
  Result := -1;
  TB := ComputeToolbar(W, H);
  for I := 0 to TB.Count - 1 do
    if TB.Buttons[I].Rect.Contains(PointF(X, Y)) then
      Exit(TB.Buttons[I].ID);
end;

procedure TSkiaGPUPowder3D.ToolbarClicked(ID: Integer);
begin
  if ID < 0 then
    Exit;
  if ID < 18 then
    FSelectedMaterial := MATERIAL_BUTTONS[ID].Mat
  else if ID = BTN_BRUSH_MINUS then
  begin
    FBrushRadius := ClampI(FBrushRadius - 1, 1, 10);
  end
  else if ID = BTN_BRUSH_PLUS then
  begin
    FBrushRadius := ClampI(FBrushRadius + 1, 1, 10);
  end
  else if ID = BTN_RESET then
  begin
    FPendingClear := True;
    FPainting := False;
  end
  else if ID = BTN_DOCK_SWITCH then
  begin
    FSidebarRight := not FSidebarRight;
    FPainting := False;
    FOrbiting := False;
  end
  else if (ID >= BTN_PRESET_FIRST) and (ID <= BTN_PRESET_FIRST + 2) then
  begin
    FPendingPreset := ID - BTN_PRESET_FIRST + 1;
    FPainting := False;
  end;
end;

{ =============================================================================
  SKIA HUD (drawn in RenderEffect on the worker thread)
============================================================================= }

procedure TSkiaGPUPowder3D.DrawHUD(const ACanvas: ISkCanvas; ViewW, ViewH: Integer);
var
  TB: TPowderToolbar;
  I, HoverID: Integer;
  Btn: TPowderButton;
  Paint: ISkPaint;
  Font, SmallFont, MatFont: ISkFont;
  Typeface: ISkTypeface;
  SelMat: TMaterialType;
  BR: Integer;
  MX, MY: Single;
  Txt, DockLabel: string;
  TW: Single;
  SideRight: Boolean;
  InfoRect, SwatchRect, CaptionRect: TRectF;
  BrushMinusRect, BrushPlusRect: TRectF;
  SwatchColor: TAlphaColor;
begin
  FParamLock.Acquire;
  try
    SelMat := FSelectedMaterial;
    BR := FBrushRadius;
    MX := FMousePos.X;
    MY := FMousePos.Y;
    SideRight := FSidebarRight;
  finally
    FParamLock.Release;
  end;
  HoverID := HitTestToolbar(MX, MY, ViewW, ViewH);

  Typeface := TSkTypeface.MakeDefault;
  Font := TSkFont.Create(Typeface, 12);
  SmallFont := TSkFont.Create(Typeface, 9);
  MatFont := TSkFont.Create(Typeface, 12.5);
  Paint := TSkPaint.Create(TSkPaintStyle.Fill);
  Paint.AntiAlias := True;

  // ---- Info panel (shifts right when sidebar is docked left) -----------------
  InfoRect := ComputeInfoRect(ViewW, ViewH, SideRight);
  Paint.Color := $C0101420;
  ACanvas.DrawRoundRect(InfoRect, 6, 6, Paint);
  Paint.Color := TAlphaColors.White;
  ACanvas.DrawSimpleText(Format('Skia + OpenGL 4.3 | 3D Falling Sand %dx%dx%d | %d FPS',
    [GRID_X, GRID_Y, GRID_Z, GetRealFPS]), InfoRect.Left + 8, 24, Font, Paint);
  Paint.Color := $FFB8C4D8;
  ACanvas.DrawSimpleText(Format('%s brush %d | LMB: paint | RMB/MMB: orbit | Wheel: zoom | WASD/QE/Home',
    [GetMaterialName(SelMat), BR]), InfoRect.Left + 8, 45, SmallFont, Paint);

  // ---- Vertical sidebar -------------------------------------------------------
  TB := ComputeToolbar(ViewW, ViewH);
  if TB.Count = 0 then
    Exit;

  Paint.Color := $E80B0E18;
  ACanvas.DrawRoundRect(TB.BarRect, 8, 8, Paint);

  BrushMinusRect := RectF(0, 0, 0, 0);
  BrushPlusRect := RectF(0, 0, 0, 0);

  for I := 0 to TB.Count - 1 do
  begin
    Btn := TB.Buttons[I];
    case Btn.Kind of
      TPowderButtonKind.bkDock:
      begin
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FF232C3C;
        ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        if Btn.ID = HoverID then
        begin
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.5;
          Paint.Color := $A0FFFFFF;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        end;
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FFE6ECF5;
        if SideRight then
          DockLabel := '<< Dock Left'
        else
          DockLabel := 'Dock Right >>';
        TW := SmallFont.MeasureText(DockLabel);
        ACanvas.DrawSimpleText(DockLabel,
          Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5,
          Btn.Rect.Top + (Btn.Rect.Height + 9) * 0.5,
          SmallFont, Paint);
      end;

      TPowderButtonKind.bkMaterial:
      begin
        // Card background
        if MATERIAL_BUTTONS[Btn.ID].Mat = SelMat then
        begin
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF26334A;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.5;
          Paint.Color := $FFE0E8F5;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        end
        else
        begin
          Paint.Style := TSkPaintStyle.Fill;
          Paint.Color := $FF18202E;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          if Btn.ID = HoverID then
          begin
            Paint.Style := TSkPaintStyle.Stroke;
            Paint.StrokeWidth := 1.2;
            Paint.Color := $80FFFFFF;
            ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
          end;
        end;

        // Swatch (14x14 rounded square, left side of card)
        SwatchRect := RectF(
          Btn.Rect.Left + 6,
          Btn.Rect.Top + (Btn.Rect.Height - 14) / 2,
          Btn.Rect.Left + 20,
          Btn.Rect.Top + (Btn.Rect.Height + 14) / 2);
        SwatchColor := MATERIAL_BUTTONS[Btn.ID].Swatch;
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := SwatchColor;
        ACanvas.DrawRoundRect(SwatchRect, 3, 3, Paint);
        // 1px border: darker for light swatches, subtle white for dark
        Paint.Style := TSkPaintStyle.Stroke;
        Paint.StrokeWidth := 1;
        if IsLightColor(SwatchColor) then
          Paint.Color := $C0202830
        else
          Paint.Color := $60FFFFFF;
        ACanvas.DrawRoundRect(SwatchRect, 3, 3, Paint);

        // Full material name, right of swatch
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FFF2F6FC;
        CaptionRect := RectF(SwatchRect.Right + 6, Btn.Rect.Top,
          Btn.Rect.Right - 4, Btn.Rect.Bottom);
        Txt := GetMaterialName(MATERIAL_BUTTONS[Btn.ID].Mat);
        ACanvas.DrawSimpleText(Txt, CaptionRect.Left,
          CaptionRect.Top + (CaptionRect.Height + 11) * 0.5 - 1,
          MatFont, Paint);
      end;

      TPowderButtonKind.bkBrushMinus:
      begin
        BrushMinusRect := Btn.Rect;
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FF232C3C;
        ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        if Btn.ID = HoverID then
        begin
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.5;
          Paint.Color := $A0FFFFFF;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        end;
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FFE6ECF5;
        TW := MatFont.MeasureText('-');
        ACanvas.DrawSimpleText('-',
          Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5,
          Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5,
          MatFont, Paint);
      end;

      TPowderButtonKind.bkBrushPlus:
      begin
        BrushPlusRect := Btn.Rect;
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FF232C3C;
        ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        if Btn.ID = HoverID then
        begin
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.5;
          Paint.Color := $A0FFFFFF;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        end;
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FFE6ECF5;
        TW := MatFont.MeasureText('+');
        ACanvas.DrawSimpleText('+',
          Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5,
          Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5,
          MatFont, Paint);
      end;

      TPowderButtonKind.bkReset:
      begin
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FF232C3C;
        ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        if Btn.ID = HoverID then
        begin
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.5;
          Paint.Color := $A0FFFFFF;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        end;
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FFE6ECF5;
        TW := MatFont.MeasureText('Reset');
        ACanvas.DrawSimpleText('Reset',
          Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5,
          Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5,
          MatFont, Paint);
      end;

      TPowderButtonKind.bkPreset:
      begin
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FF232C3C;
        ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        if Btn.ID = HoverID then
        begin
          Paint.Style := TSkPaintStyle.Stroke;
          Paint.StrokeWidth := 1.5;
          Paint.Color := $A0FFFFFF;
          ACanvas.DrawRoundRect(Btn.Rect, 4, 4, Paint);
        end;
        Paint.Style := TSkPaintStyle.Fill;
        Paint.Color := $FFE6ECF5;
        Txt := PRESET_CAPTIONS[Btn.ID - BTN_PRESET_FIRST];
        TW := MatFont.MeasureText(Txt);
        ACanvas.DrawSimpleText(Txt,
          Btn.Rect.Left + (Btn.Rect.Width - TW) * 0.5,
          Btn.Rect.Top + (Btn.Rect.Height + 11) * 0.5,
          MatFont, Paint);
      end;
    end;
  end;

  // Brush label centered between - and +
  if (BrushMinusRect.Width > 0) and (BrushPlusRect.Width > 0) then
  begin
    Txt := Format('Brush: %d', [BR]);
    TW := MatFont.MeasureText(Txt);
    Paint.Style := TSkPaintStyle.Fill;
    Paint.Color := TAlphaColors.White;
    ACanvas.DrawSimpleText(Txt,
      BrushMinusRect.Right + (BrushPlusRect.Left - BrushMinusRect.Right - TW) * 0.5,
      BrushMinusRect.Top + (BrushMinusRect.Height + 11) * 0.5,
      MatFont, Paint);
  end;
end;

{ =============================================================================
  RENDER EFFECT (worker thread)
============================================================================= }

procedure TSkiaGPUPowder3D.RenderEffect(const ACanvas: ISkCanvas; const ADest: TRectF; const ATime: Double);
var
  ViewW, ViewH, SimW, SimH: Integer;
  ImgInfo: TSkImageInfo;
  GPUImg: ISkImage;
  Typeface: ISkTypeface;
  Font: ISkFont;
  Paint: ISkPaint;
begin
  ViewW := Round(ADest.Width);
  ViewH := Round(ADest.Height);
  if (ViewW <= 0) or (ViewH <= 0) then
    Exit;
  if not Active then
  begin
    inherited RenderEffect(ACanvas, ADest, ATime);
    Exit;
  end;
  if not InitOffscreenGL then
  begin
    // GL 4.3 not available: draw the error instead of a black box
    ACanvas.Clear($FF1A0000);
    Typeface := TSkTypeface.MakeDefault;
    Font := TSkFont.Create(Typeface, 16);
    Paint := TSkPaint.Create;
    Paint.Color := TAlphaColors.White;
    ACanvas.DrawSimpleText('GL 4.3 Error: ' + FErrorMsg, 20, 40, Font, Paint);
    Exit;
  end;

  // Automatic half-resolution simulation scaling for large windows
  if (ViewW > 1100) or (ViewH > 750) then
  begin
    SimW := ViewW div 2;
    SimH := ViewH div 2;
  end
  else
  begin
    SimW := ViewW;
    SimH := ViewH;
  end;

  FViewW := ViewW;
  FViewH := ViewH;

  DispatchPowder3D(ATime, 1.0 / 60.0, ViewW, ViewH, SimW, SimH);

  // Compute-thread FPS measurement (like uSkiaGPULiquid)
  if FGPULastTime <= 0 then
    FGPULastTime := ATime;
  Inc(FGPUFrameCount);
  if (ATime - FGPULastTime) >= 1.0 then
  begin
    FGPURealFPS := Round(FGPUFrameCount / (ATime - FGPULastTime));
    FGPUFrameCount := 0;
    FGPULastTime := ATime;
  end;

  // Composite the raymarched frame (zero-copy raster wrap, BGRA8888)
  ACanvas.Clear(TAlphaColors.Black);
  ImgInfo := TSkImageInfo.Create(SimW, SimH, TSkColorType.BGRA8888, TSkAlphaType.Premul);
  GPUImg := TSkImage.MakeFromRaster(ImgInfo, Pointer(FPixelBuffer), SimW * 4);
  if Assigned(GPUImg) then
    ACanvas.DrawImageRect(GPUImg, RectF(0, 0, SimW, SimH), RectF(0, 0, ViewW, ViewH), TSkSamplingOptions.Medium);

  // Built-in Skia HUD: material toolbar, presets, brush + info panel
  DrawHUD(ACanvas, ViewW, ViewH);
end;

{ =============================================================================
  MOUSE INPUT (main thread; shared state is guarded by FParamLock)
============================================================================= }

procedure TSkiaGPUPowder3D.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Single);
var
  ID: Integer;
  TB: TPowderToolbar;
  InfoRect: TRectF;
  Side: Boolean;
  OverUI, ShouldFocus: Boolean;
begin
  inherited;
  ShouldFocus := False;
  FParamLock.Acquire;
  try
    FMousePos := PointF(X, Y);
    if Button = TMouseButton.mbLeft then
    begin
      Side := FSidebarRight;
      TB := ComputeToolbar(Width, Height);
      InfoRect := ComputeInfoRect(Width, Height, Side);
      OverUI := TB.BarRect.Contains(PointF(X, Y)) or InfoRect.Contains(PointF(X, Y));
      if OverUI then
      begin
        ID := HitTestToolbar(X, Y, Width, Height);
        if ID >= 0 then
          ToolbarClicked(ID);
      end
      else
      begin
        FPainting := True;
        ShouldFocus := True;
      end;
    end
    else if (Button = TMouseButton.mbRight) or (Button = TMouseButton.mbMiddle) then
    begin
      FOrbiting := True;
      FOrbitLast := PointF(X, Y);
    end;
  finally
    FParamLock.Release;
  end;
  if ShouldFocus then
    SetFocus;
end;

procedure TSkiaGPUPowder3D.MouseMove(Shift: TShiftState; X, Y: Single);
var
  D: TPointF;
  TB: TPowderToolbar;
  InfoRect: TRectF;
  Side: Boolean;
begin
  inherited;
  FParamLock.Acquire;
  try
    FMousePos := PointF(X, Y);
    if FOrbiting then
    begin
      D := PointF(X - FOrbitLast.X, Y - FOrbitLast.Y);
      FOrbitLast := PointF(X, Y);
      FYaw := FYaw + D.X * 0.008;
      FPitch := ClampF(FPitch + D.Y * 0.008, -1.50, 1.50);
    end;
    // Moving over UI stops painting immediately (drag out of viewport)
    if FPainting then
    begin
      Side := FSidebarRight;
      TB := ComputeToolbar(Width, Height);
      InfoRect := ComputeInfoRect(Width, Height, Side);
      if TB.BarRect.Contains(PointF(X, Y)) or InfoRect.Contains(PointF(X, Y)) then
        FPainting := False;
    end;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaGPUPowder3D.MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Single);
begin
  inherited;
  FParamLock.Acquire;
  try
    FMousePos := PointF(X, Y);
    if Button = TMouseButton.mbLeft then
      FPainting := False
    else if (Button = TMouseButton.mbRight) or (Button = TMouseButton.mbMiddle) then
      FOrbiting := False;
  finally
    FParamLock.Release;
  end;
end;

procedure TSkiaGPUPowder3D.MouseWheel(Shift: TShiftState; WheelDelta: Integer; var Handled: Boolean);
begin
  FParamLock.Acquire;
  try
    // Sign-based zoom: robust against different wheel-delta magnitudes
    if WheelDelta > 0 then
      FDist := ClampF(FDist / 1.12, 0.55, 6.50)
    else if WheelDelta < 0 then
      FDist := ClampF(FDist * 1.12, 0.55, 6.50);
  finally
    FParamLock.Release;
  end;
  Handled := True;
end;

{ -----------------------------------------------------------------------------
  KEYBOARD CAMERA (main thread; state guarded by FParamLock)

  WASD / arrow keys pan the camera target on the XZ plane relative to the
  current yaw (W = towards the box, S = away, A/D = sideways), Q/E lower /
  raise the look-at height, Home resets target + orbit to the default.
  The target is clamped to +-0.55 in X and Z so the box never leaves the
  rendered frustum. KeyDown auto-repeats while the key is held.
----------------------------------------------------------------------------- }
procedure TSkiaGPUPowder3D.KeyDown(var Key: Word; var KeyChar: Char; Shift: TShiftState);
var
  FwdX, FwdZ, RgtX, RgtZ, Step: Single;
  Handled: Boolean;
begin
  Step := 0.09;
  Handled := False;
  FParamLock.Acquire;
  try
    // Camera looks toward (-Sin(yaw), -Cos(yaw)) in the world XZ plane.
    // Camera right vector is (Cos(yaw), -Sin(yaw)).
    // -> W/Up moves the target forward (into the scene), S/Down moves it
    //    backward, A/Left strafes left, D/Right strafes right.
    FwdX := -Sin(FYaw);
    FwdZ := -Cos(FYaw);
    RgtX := Cos(FYaw);
    RgtZ := -Sin(FYaw);
    case Key of
      vkW, vkUp:
      begin
        FTargetX := FTargetX + FwdX * Step;
        FTargetZ := FTargetZ + FwdZ * Step;
        Handled := True;
      end;
      vkS, vkDown:
      begin
        FTargetX := FTargetX - FwdX * Step;
        FTargetZ := FTargetZ - FwdZ * Step;
        Handled := True;
      end;
      vkA, vkLeft:
      begin
        FTargetX := FTargetX - RgtX * Step;
        FTargetZ := FTargetZ - RgtZ * Step;
        Handled := True;
      end;
      vkD, vkRight:
      begin
        FTargetX := FTargetX + RgtX * Step;
        FTargetZ := FTargetZ + RgtZ * Step;
        Handled := True;
      end;
      vkQ:
      begin
        FTargetY := ClampF(FTargetY - Step, -0.45, 0.55);
        Handled := True;
      end;
      vkE:
      begin
        FTargetY := ClampF(FTargetY + Step, -0.45, 0.55);
        Handled := True;
      end;
      vkHome:
      begin
        FTargetX := 0;
        FTargetY := 0;
        FTargetZ := 0;
        FYaw := -0.62;
        FPitch := 0.42;
        FDist := 2.75;
        Handled := True;
      end;
    end;
    if Handled then
    begin
      FTargetX := ClampF(FTargetX, -0.55, 0.55);
      FTargetZ := ClampF(FTargetZ, -0.55, 0.55);
    end;
  finally
    FParamLock.Release;
  end;
  if Handled then
    Key := 0
  else
    inherited;
end;

procedure TSkiaGPUPowder3D.KeyUp(var Key: Word; var KeyChar: Char; Shift: TShiftState);
begin
  inherited;
end;

end.
