require "xml"
require "./libs"

# A UI described entirely by one SVG document.
#
# - Elements with class "button" (and an id) are clickable; hit-testing uses
#   librsvg's geometry for that element, so any shape/group works.
# - The document is kept as an XML DOM: handlers mutate it (text, attributes)
#   and the UI re-renders from it.
class SvgUi
  alias Handler = ->

  HOVER_OPACITY = "0.8"
  PRESS_OPACITY = "0.6"

  getter doc : XML::Node
  @handlers = {} of String => Handler
  @buttons : Array(String)
  @handle = Pointer(Void).null
  @window = Pointer(Void).null
  @width = 0
  @height = 0
  @hover : String? = nil
  @pressed : String? = nil
  @running = false

  def initialize(svg : String)
    @doc = XML.parse(svg)
    @buttons = @doc.xpath_nodes("//*[@id and contains(concat(' ', normalize-space(@class), ' '), ' button ')]").map(&.["id"])
  end

  def self.from_file(path : String)
    new(File.read(path))
  end

  def on_click(id : String, &block : Handler)
    raise ArgumentError.new("no element with class=\"button\" and id=#{id.inspect}") unless @buttons.includes?(id)
    @handlers[id] = block
  end

  def node(id : String) : XML::Node
    @doc.xpath_node("//*[@id='#{id}']") || raise ArgumentError.new("no element with id=#{id.inspect}")
  end

  def set_text(id : String, text : String)
    node(id).content = text
  end

  def set_attr(id : String, name : String, value : String)
    node(id)[name] = value
  end

  def quit
    @running = false
  end

  # Opens a window and runs the event loop until the window is closed or `quit` is called.
  def run(title : String, width : Int32, height : Int32)
    raise "SDL_Init: #{String.new(LibSDL.get_error)}" if LibSDL.init(LibSDL::INIT_VIDEO) != 0
    @window = LibSDL.create_window(title, LibSDL::WINDOWPOS_CENTERED, LibSDL::WINDOWPOS_CENTERED, width, height, LibSDL::WINDOW_RESIZABLE)
    raise "SDL_CreateWindow: #{String.new(LibSDL.get_error)}" if @window.null?
    arrow = LibSDL.create_system_cursor(LibSDL::SYSTEM_CURSOR_ARROW)
    hand = LibSDL.create_system_cursor(LibSDL::SYSTEM_CURSOR_HAND)

    @running = true
    draw_window
    event = LibSDL::Event.new
    while @running && LibSDL.wait_event(pointerof(event)) == 1
      case event.type
      when LibSDL::QUIT
        @running = false
      when LibSDL::WINDOWEVENT
        draw_window if (event.which & 0xFF) == LibSDL::WINDOWEVENT_EXPOSED || window_resized?
      when LibSDL::MOUSEMOTION
        if move(event.x, event.y)
          LibSDL.set_cursor(@hover ? hand : arrow)
          draw_window
        end
      when LibSDL::MOUSEBUTTONDOWN
        draw_window if press(event.x, event.y)
      when LibSDL::MOUSEBUTTONUP
        draw_window if release(event.x, event.y)
      end
    end
  ensure
    LibGObject.object_unref(@handle) unless @handle.null?
    LibSDL.destroy_window(@window) unless @window.null?
    LibSDL.quit
  end

  # Headless: render the current state to a PNG (used for testing without a display).
  def render_png(path : String, width : Int32, height : Int32)
    @width, @height = width, height
    surface = LibCairo.image_surface_create(LibCairo::FORMAT_ARGB32, width, height)
    draw(surface)
    LibCairo.surface_write_to_png(surface, path)
    LibCairo.surface_destroy(surface)
  end

  # Headless: simulate a click at window coordinates; returns the clicked id.
  def click(x : Int32, y : Int32) : String?
    press(x, y)
    id = @pressed
    release(x, y)
    id
  end

  private def move(x, y) : Bool
    id = hit(x, y)
    return false if id == @hover
    @hover = id
    restyle
    true
  end

  private def press(x, y) : Bool
    @pressed = hit(x, y)
    restyle
    !@pressed.nil?
  end

  private def release(x, y) : Bool
    id = @pressed
    return false unless id
    @pressed = nil
    @handlers[id]?.try &.call if hit(x, y) == id
    restyle
    true
  end

  private def restyle
    @buttons.each do |id|
      opacity = if id == @pressed
                  PRESS_OPACITY
                elsif id == @hover
                  HOVER_OPACITY
                end
      if opacity
        set_attr(id, "opacity", opacity)
      else
        node(id).delete("opacity")
      end
    end
  end

  private def window_resized? : Bool
    surface = LibSDL.get_window_surface(@window).value
    surface.w != @width || surface.h != @height
  end

  private def draw_window
    surface = LibSDL.get_window_surface(@window).value
    @width, @height = surface.w, surface.h
    cairo_surface = LibCairo.image_surface_create_for_data(surface.pixels.as(UInt8*), LibCairo::FORMAT_RGB24, surface.w, surface.h, surface.pitch)
    draw(cairo_surface)
    LibCairo.surface_destroy(cairo_surface)
    LibSDL.update_window_surface(@window)
  end

  # Re-parses the DOM into a librsvg handle and paints it, scaled to fit the viewport.
  private def draw(cairo_surface)
    svg = @doc.to_xml
    error = Pointer(LibGObject::GError).null
    handle = LibRsvg.handle_new_from_data(svg.to_unsafe, svg.bytesize, pointerof(error))
    raise_gerror("parse SVG", error) if handle.null?
    LibGObject.object_unref(@handle) unless @handle.null?
    @handle = handle

    cr = LibCairo.create(cairo_surface)
    LibCairo.set_source_rgb(cr, 1, 1, 1)
    LibCairo.paint(cr)
    viewport = self.viewport
    raise_gerror("render SVG", error) if LibRsvg.handle_render_document(@handle, cr, pointerof(viewport), pointerof(error)) == 0
    LibCairo.destroy(cr)
    LibCairo.surface_flush(cairo_surface)
  end

  # Topmost button (last in document order) whose bounds contain the point.
  private def hit(x, y) : String?
    return nil if @handle.null?
    viewport = self.viewport
    @buttons.reverse_each do |id|
      ink = LibRsvg::Rectangle.new
      logical = LibRsvg::Rectangle.new
      error = Pointer(LibGObject::GError).null
      if LibRsvg.handle_get_geometry_for_layer(@handle, "##{id}", pointerof(viewport), pointerof(ink), pointerof(logical), pointerof(error)) != 0
        return id if x >= ink.x && x < ink.x + ink.width && y >= ink.y && y < ink.y + ink.height
      else
        LibGObject.error_free(error)
      end
    end
    nil
  end

  private def viewport
    LibRsvg::Rectangle.new(x: 0.0, y: 0.0, width: @width.to_f, height: @height.to_f)
  end

  private def raise_gerror(what, error)
    message = error.null? ? "unknown error" : String.new(error.value.message)
    LibGObject.error_free(error) unless error.null?
    raise "#{what}: #{message}"
  end
end
