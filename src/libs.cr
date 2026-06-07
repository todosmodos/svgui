# Minimal C bindings: SDL2 (window + input), cairo (pixel buffer), librsvg (SVG rendering + hit geometry),
# plus two libxml2 functions missing from Crystal's XML module (used to repeat table rows).
# Link runtime SONAMEs directly; Crystal bindings need no GUI development packages.

require "xml"

@[Link(ldflags: "-l:libSDL2-2.0.so.0")]
lib LibSDL
  INIT_VIDEO          = 0x20_u32
  WINDOWPOS_CENTERED  = 0x2FFF0000
  WINDOW_RESIZABLE    = 0x20_u32
  QUIT                = 0x100_u32
  WINDOWEVENT         = 0x200_u32
  KEYDOWN             = 0x300_u32
  KEYUP               = 0x301_u32
  TEXTINPUT           = 0x303_u32
  MOUSEMOTION         = 0x400_u32
  MOUSEBUTTONDOWN     = 0x401_u32
  MOUSEBUTTONUP       = 0x402_u32
  MOUSEWHEEL          = 0x403_u32
  BUTTON_LEFT         = 1
  KMOD_SHIFT          = 0x0003
  KMOD_CTRL           = 0x00C0
  KMOD_ALT            = 0x0300
  SYSTEM_CURSOR_ARROW = 0
  SYSTEM_CURSOR_IBEAM = 1
  SYSTEM_CURSOR_HAND  = 11

  struct Rect
    x : Int32
    y : Int32
    w : Int32
    h : Int32
  end

  struct Surface
    flags : UInt32
    format : Void*
    w : Int32
    h : Int32
    pitch : Int32
    pixels : Void*
  end

  fun init = SDL_Init(flags : UInt32) : Int32
  fun quit = SDL_Quit
  fun get_error = SDL_GetError : UInt8*
  fun create_window = SDL_CreateWindow(title : UInt8*, x : Int32, y : Int32, w : Int32, h : Int32, flags : UInt32) : Void*
  fun destroy_window = SDL_DestroyWindow(win : Void*)
  fun get_window_surface = SDL_GetWindowSurface(win : Void*) : Surface*
  fun update_window_surface = SDL_UpdateWindowSurface(win : Void*) : Int32
  fun update_window_surface_rects = SDL_UpdateWindowSurfaceRects(win : Void*, rects : Rect*, count : Int32) : Int32
  # SDL_Event is a 56-byte union; it is read by byte offset in SvgUi#dispatch.
  fun wait_event = SDL_WaitEvent(event : UInt8*) : Int32
  fun poll_event = SDL_PollEvent(event : UInt8*) : Int32
  fun start_text_input = SDL_StartTextInput
  fun get_mod_state = SDL_GetModState : Int32
  fun set_clipboard_text = SDL_SetClipboardText(text : UInt8*) : Int32
  fun get_clipboard_text = SDL_GetClipboardText : UInt8*
  fun has_clipboard_text = SDL_HasClipboardText : Int32
  fun free = SDL_free(mem : Void*)
  fun get_key_name = SDL_GetKeyName(key : Int32) : UInt8*
  fun create_system_cursor = SDL_CreateSystemCursor(id : Int32) : Void*
  fun set_cursor = SDL_SetCursor(cursor : Void*)
end

# Only used to read the Xft.dpi X resource (the desktop's UI scale on X11), no D-Bus involved.
@[Link(ldflags: "-l:libX11.so.6")]
lib LibX11
  fun open_display = XOpenDisplay(name : UInt8*) : Void*
  fun close_display = XCloseDisplay(display : Void*) : Int32
  fun resource_manager_string = XResourceManagerString(display : Void*) : UInt8*
end

@[Link(ldflags: "-l:libcairo.so.2")]
lib LibCairo
  FORMAT_ARGB32 = 0
  FORMAT_RGB24  = 1

  fun image_surface_create = cairo_image_surface_create(format : Int32, w : Int32, h : Int32) : Void*
  fun image_surface_create_for_data = cairo_image_surface_create_for_data(data : UInt8*, format : Int32, w : Int32, h : Int32, stride : Int32) : Void*
  fun surface_flush = cairo_surface_flush(surface : Void*)
  fun image_surface_get_data = cairo_image_surface_get_data(surface : Void*) : UInt8*
  fun image_surface_get_stride = cairo_image_surface_get_stride(surface : Void*) : Int32
  fun surface_destroy = cairo_surface_destroy(surface : Void*)
  fun surface_write_to_png = cairo_surface_write_to_png(surface : Void*, filename : UInt8*) : Int32
  fun create = cairo_create(surface : Void*) : Void*
  fun destroy = cairo_destroy(cr : Void*)
  fun set_source_rgb = cairo_set_source_rgb(cr : Void*, r : Float64, g : Float64, b : Float64)
  fun paint = cairo_paint(cr : Void*)
  fun rectangle = cairo_rectangle(cr : Void*, x : Float64, y : Float64, w : Float64, h : Float64)
  fun clip = cairo_clip(cr : Void*)
end

@[Link(ldflags: "-l:libgobject-2.0.so.0 -l:libglib-2.0.so.0")]
lib LibGObject
  struct GError
    domain : UInt32
    code : Int32
    message : UInt8*
  end

  fun object_unref = g_object_unref(obj : Void*)
  fun error_free = g_error_free(err : GError*)
end

@[Link(ldflags: "-l:librsvg-2.so.2")]
lib LibRsvg
  struct Rectangle
    x : Float64
    y : Float64
    width : Float64
    height : Float64
  end

  fun handle_new_from_data = rsvg_handle_new_from_data(data : UInt8*, len : LibC::SizeT, error : LibGObject::GError**) : Void*
  fun handle_render_document = rsvg_handle_render_document(handle : Void*, cr : Void*, viewport : Rectangle*, error : LibGObject::GError**) : Int32
  fun handle_get_geometry_for_layer = rsvg_handle_get_geometry_for_layer(handle : Void*, id : UInt8*, viewport : Rectangle*, ink : Rectangle*, logical : Rectangle*, error : LibGObject::GError**) : Int32
end

lib LibXML
  fun xmlCopyNode(node : Node*, recursive : Int32) : Node*
  fun xmlAddNextSibling(cur : Node*, elem : Node*) : Node*
end
