require "./libs"

# A UI described entirely by one SVG document.
#
# Widgets are ordinary SVG elements marked with a class (see ui.svg for full examples):
#
#   class="button"    id required               click -> on_click(id)
#   class="checkbox"  data-checked="true|false" click toggles -> on_change(id, "true"/"false")
#   class="radio"     data-group, data-value    click checks it -> on_change(group, value)
#   class="input"     child .value (tspan), optional .caret / .placeholder; typing -> on_change(id, text)
#   class="dropdown"  children .field (with .label), .menu containing .option[data-value] -> on_change(id, value)
#   class="table"     children .th (header texts), one .row template with .cell texts,
#                     data-rows (visible rows), data-row-height; optional .track/.thumb scrollbar
#
# All widget state lives in the DOM as data-* attributes (data-checked, data-hover, data-pressed,
# data-focused, data-empty, data-open, data-selected, data-odd), so the SVG's own CSS decides how
# every state looks. Elements later in the document are on top: put dropdowns last.
class SvgUi
  enum Kind
    Button
    Checkbox
    Radio
    Input
    DropdownField
    DropdownMenu
    DropdownOption
    TableArea
    TableHeader
    TableRow

    def clickable?
      !(dropdown_menu? || table_area?)
    end
  end

  record Target, id : String, kind : Kind, widget : String, index : Int32 = -1

  enum MouseAction
    Move
    Down
    Up
    Wheel
  end

  # x/y are window pixels; target is the id of the widget element under the pointer (if any);
  # button is 1 left, 2 middle, 3 right; wheel is +up/-down.
  record MouseEvent, action : MouseAction, x : Int32, y : Int32, target : String?, button : Int32 = 0, wheel : Int32 = 0

  enum KeyAction
    Down
    Up
    Text
  end

  # Handlers run before the built-in widget behaviour; set `handled = true` to suppress it.
  class KeyEvent
    getter action : KeyAction
    getter key : String # SDL key name: "A", "Return", "Up", "Delete", ...
    getter sym : Int32
    getter mods : Int32
    getter text : String # typed text, for KeyAction::Text
    property handled = false

    def initialize(@action, @key, @sym, @mods, @text = "")
    end

    def ctrl?
      @mods & LibSDL::KMOD_CTRL != 0
    end

    def shift?
      @mods & LibSDL::KMOD_SHIFT != 0
    end

    def alt?
      @mods & LibSDL::KMOD_ALT != 0
    end

    def to_s(io)
      io << @action.to_s.downcase << ' '
      io << (@action.text? ? @text.inspect : [ctrl? ? "Ctrl" : nil, alt? ? "Alt" : nil, shift? ? "Shift" : nil, @key].compact.join('+'))
    end
  end

  class Table
    property rows = [] of Array(String)
    property offset = 0
    property selected : Array(String)? = nil
    property sort_col : Int32? = nil
    property sort_desc = false
    getter slots : Array(XML::Node)
    getter cells : Array(Array(XML::Node))
    getter headers : Array(XML::Node)
    getter labels : Array(String)
    getter thumb : XML::Node?
    getter track : {Float64, Float64}?

    def initialize(@slots, @cells, @headers, @labels, @thumb, @track)
    end
  end

  KEY_BACKSPACE = 8
  KEY_TAB       = 9
  KEY_RETURN    = 13
  KEY_ESCAPE    = 27
  KEY_DELETE    = 127
  KEY_KP_ENTER  = 0x40000058
  KEY_DOWN      = 0x40000051
  KEY_UP        = 0x40000052
  KEY_RIGHT     = 0x4000004F
  KEY_LEFT      = 0x40000050
  KEY_HOME      = 0x4000004A
  KEY_END       = 0x4000004D

  # Caret and selection of a text input, in characters; scroll is the horizontal text offset in SVG units.
  class EditState
    property cursor = 0
    property anchor = 0
    property scroll = 0.0
    property centers : Array(Float64)? = nil # caret x positions measured for centers_text
    property centers_text : String? = nil
  end

  @doc : XML::Node
  @nodes = {} of String => XML::Node
  @targets = [] of Target
  @options = {} of String => Array(XML::Node)
  @inputs = [] of String
  @tables = {} of String => Table
  @on_click = {} of String => ->
  @on_change = {} of String => String ->
  @on_select = {} of String => Array(String) ->
  @on_mouse = [] of MouseEvent ->
  @on_key = [] of KeyEvent ->
  @boxes : Hash(String, LibRsvg::Rectangle)? = nil
  @handle = Pointer(Void).null
  @window = Pointer(Void).null
  @cursors = [] of Void*
  @cursor = -1
  @width = 0
  @height = 0
  @mouse = {0, 0}
  @dirty = true
  @hover : Target? = nil
  @pressed : Target? = nil
  @focus : String? = nil
  @open : String? = nil
  @running = false
  @auto_id = 0
  @edits = {} of String => EditState
  @drag : String? = nil # input being selected with the mouse
  @clipboard = ""       # used when there is no window (headless)
  @background = {1.0, 1.0, 1.0}
  @view_box : {Float64, Float64, Float64, Float64}? = nil
  @frames = 0
  @full_redraw = true                     # next frame repaints the whole window
  @damage = [] of LibRsvg::Rectangle      # areas (SVG units) to repaint in the next frame
  @damaged = Set(String).new              # ids whose new area is added once the frame is parsed
  @layout_dirty = true                    # widget bounds must be re-measured after the next frame
  @canvas = Pointer(Void).null            # headless stand-in for the window surface
  @canvas_size = {0, 0}
  @started = Time.instant

  # Print events, hover changes, widget actions and frame timings to stderr.
  property debug = false

  def initialize(svg : String)
    @doc = XML.parse(svg)
    # Colour around the drawing when the window's aspect ratio differs from the SVG's.
    if (bg = @doc.first_element_child.try(&.["data-background"]?)) && (m = bg.match(/^#([0-9a-fA-F]{2})([0-9a-fA-F]{2})([0-9a-fA-F]{2})$/))
      @background = {m[1].to_i(16) / 255.0, m[2].to_i(16) / 255.0, m[3].to_i(16) / 255.0}
    end
    query = %w(button checkbox radio input dropdown table).map { |k| cls(k) }.join(" or ")
    @doc.xpath_nodes("//*[#{query}]").to_a.each { |n| setup(n) }
  end

  # --- Application API -----------------------------------------------------------------------

  def on_click(id : String, &block : ->)
    @on_click[id] = block
  end

  def on_change(id : String, &block : String ->)
    @on_change[id] = block
  end

  def on_select(table_id : String, &block : Array(String) ->)
    @on_select[table_id] = block
  end

  # Every mouse move / button / wheel event.
  def on_mouse(&block : MouseEvent ->)
    @on_mouse << block
  end

  # Every key press / release and typed text; runs before widget handling (see KeyEvent#handled).
  def on_key(&block : KeyEvent ->)
    @on_key << block
  end

  # True while a text input has keyboard focus.
  def typing? : Bool
    !@focus.nil?
  end

  def node(id : String) : XML::Node
    @nodes[id]? || @doc.xpath_node("//*[@id='#{id}']") || raise ArgumentError.new("no element with id=#{id.inspect}")
  end

  def set_text(id : String, text : String)
    text!(node(id), text)
  end

  # Input text, dropdown value, or the checked value of a radio group (pass the group name).
  def value(id : String) : String
    if n = @nodes[id]?
      return n["data-value"]? || "" if has_class?(n, "dropdown")
      return input_value(n).content if has_class?(n, "input")
      return checked?(id).to_s if has_class?(n, "checkbox")
    end
    radios(id).find { |r| r["data-checked"]? == "true" }.try { |r| r["data-value"]? } || ""
  end

  def set_value(id : String, value : String)
    n = @nodes[id]?
    if n && has_class?(n, "input")
      text!(input_value(n), value)
      mark_empty(n)
      e = edit(id)
      e.cursor = e.anchor = value.size
      update_input(id)
    elsif n && has_class?(n, "dropdown")
      select_option(n, value)
    else
      check_radio(id, value)
    end
  end

  # Visible text of the selected dropdown option.
  def label(dropdown_id : String) : String
    find(node(dropdown_id), "label").try(&.content) || ""
  end

  def checked?(id : String) : Bool
    node(id)["data-checked"]? == "true"
  end

  def set_checked(id : String, checked : Bool)
    attr!(node(id), "data-checked", checked.to_s)
  end

  def rows(table_id : String) : Array(Array(String))
    table(table_id).rows
  end

  def set_rows(table_id : String, rows : Array(Array(String)))
    t = table(table_id)
    t.rows = rows.dup
    t.selected = nil
    t.offset = 0
    sort!(t)
    refresh_table(table_id)
  end

  # Appends a row, selects it and scrolls it into view.
  def add_row(table_id : String, row : Array(String))
    t = table(table_id)
    t.rows << row
    sort!(t)
    t.selected = row
    scroll_to(t, row)
    refresh_table(table_id)
  end

  def remove_row(table_id : String, row : Array(String))
    t = table(table_id)
    t.rows.reject! &.same?(row)
    t.selected = nil if t.selected.try &.same?(row)
    clamp(t)
    refresh_table(table_id)
  end

  def selected_row(table_id : String) : Array(String)?
    table(table_id).selected
  end

  def selected_index(table_id : String) : Int32?
    t = table(table_id)
    t.selected.try { |row| t.rows.index { |r| r.same?(row) } }
  end

  # Selects a row by index (clamped), scrolls it into view and fires on_select.
  def select_index(table_id : String, index : Int32)
    t = table(table_id)
    return if t.rows.empty?
    row = t.rows[index.clamp(0, t.rows.size - 1)]
    t.selected = row
    scroll_to(t, row)
    refresh_table(table_id)
    @on_select[table_id]?.try &.call(row)
  end

  def quit
    @running = false
  end

  # UI scale of the desktop: $SVGUI_SCALE if set, else the X resource Xft.dpi / 96 (what GTK and Qt
  # use on X11), else $GDK_SCALE, else 1.0.
  def self.display_scale : Float64
    detect_scale[0]
  end

  # The scale and a description of where it came from.
  def self.detect_scale : {Float64, String}
    if (s = ENV["SVGUI_SCALE"]?.try(&.to_f?)) && s > 0
      return {s, "$SVGUI_SCALE=#{ENV["SVGUI_SCALE"]}"}
    end
    if dpi = xft_dpi
      return {dpi / 96.0, "X resource Xft.dpi=#{dpi} / 96"}
    end
    if (s = ENV["GDK_SCALE"]?.try(&.to_f?)) && s > 0
      return {s, "$GDK_SCALE=#{ENV["GDK_SCALE"]}"}
    end
    {1.0, "default (no $SVGUI_SCALE, Xft.dpi or $GDK_SCALE)"}
  end

  def self.xft_dpi : Float64?
    return nil unless ENV["DISPLAY"]?
    display = LibX11.open_display(nil)
    return nil if display.null?
    begin
      resources = LibX11.resource_manager_string(display)
      return nil if resources.null?
      String.new(resources).each_line do |line|
        key, _, value = line.partition(':')
        return value.strip.to_f? if key.strip == "Xft.dpi"
      end
      nil
    ensure
      LibX11.close_display(display)
    end
  end

  # Size of the SVG in its own units (width/height attributes, else the viewBox).
  def svg_size : {Float64, Float64}
    root = @doc.first_element_child || raise ArgumentError.new("empty document")
    w = root["width"]?.try(&.rchop("px").to_f?)
    h = root["height"]?.try(&.rchop("px").to_f?)
    return {w, h} if w && h
    box = (root["viewBox"]? || "").split(/[\s,]+/).map(&.to_f?)
    return {box[2].not_nil!, box[3].not_nil!} if box.size == 4 && box.all?
    {640.0, 480.0}
  end

  # Opens a window and runs the event loop until the window is closed or `quit` is called.
  # The window starts at the SVG's size times the desktop scale; content scales with the window.
  def run(title : String, scale : Float64? = nil)
    unless scale
      scale, source = SvgUi.detect_scale
      log "scale #{scale} from #{source}"
    end
    base_w, base_h = svg_size
    width, height = (base_w * scale).round.to_i, (base_h * scale).round.to_i
    log "SVG #{base_w}x#{base_h}, #{@targets.size} hit targets; opening #{width}x#{height} window"
    raise "SDL_Init: #{String.new(LibSDL.get_error)}" if LibSDL.init(LibSDL::INIT_VIDEO) != 0
    @window = LibSDL.create_window(title, LibSDL::WINDOWPOS_CENTERED, LibSDL::WINDOWPOS_CENTERED, width, height, LibSDL::WINDOW_RESIZABLE)
    raise "SDL_CreateWindow: #{String.new(LibSDL.get_error)}" if @window.null?
    @cursors = [LibSDL::SYSTEM_CURSOR_ARROW, LibSDL::SYSTEM_CURSOR_IBEAM, LibSDL::SYSTEM_CURSOR_HAND].map { |c| LibSDL.create_system_cursor(c) }
    LibSDL.start_text_input

    @running = true
    draw_window
    event = uninitialized StaticArray(UInt8, 56)
    while @running && LibSDL.wait_event(event.to_unsafe) == 1
      dispatch(event.to_unsafe)
      batch = 1
      while @running && LibSDL.poll_event(event.to_unsafe) == 1
        dispatch(event.to_unsafe)
        batch += 1
      end
      log "#{batch} events queued while busy, handled before one redraw" if batch > 1
      draw_window if @running && @dirty
      update_cursor
    end
  ensure
    LibGObject.object_unref(@handle) unless @handle.null?
    LibSDL.destroy_window(@window) unless @window.null?
    LibSDL.quit
  end

  # --- Input handling (called by the event loop; also usable to drive the UI headlessly) --------

  def mouse_move(x : Int32, y : Int32)
    @mouse = {x, y}
    t = hit(x, y)
    emit MouseEvent.new(:move, x, y, t.try(&.id))
    if id = @drag # extend the selection while the button is held
      edit(id).cursor = index_at(id, x, y)
      update_input(id)
    end
    return if t == @hover
    log "hover #{@hover.try(&.id) || "-"} -> #{t ? "#{t.id} (#{t.kind})" : "-"} at (#{x},#{y})"
    @hover.try { |h| attr!(node(h.id), "data-hover", nil) }
    @hover = t
    t.try { |h| attr!(node(h.id), "data-hover", "true") if h.kind.clickable? }
  end

  # clicks: 1 single, 2 double (selects a word in an input), 3 triple (selects all); mods: KMOD_* (Shift extends).
  def mouse_down(x : Int32, y : Int32, button : Int32 = LibSDL::BUTTON_LEFT, clicks : Int32 = 1, mods : Int32 = 0)
    t = hit(x, y)
    log "mouse down button #{button}#{clicks > 1 ? " x#{clicks}" : ""} at (#{x},#{y}) svg #{to_svg(x, y).map(&.round(1))} on #{t.try(&.id) || "-"}"
    emit MouseEvent.new(:down, x, y, t.try(&.id), button)
    return unless button == LibSDL::BUTTON_LEFT
    if (open = @open) && t.try(&.widget) != open
      close_dropdown # a click outside an open dropdown only closes it
      return
    end
    blur unless t.try(&.kind.input?)
    @pressed = t if t && t.kind.clickable?
    @pressed.try { |p| attr!(node(p.id), "data-pressed", "true") }
    if t && t.kind.input?
      focus(t.id)
      e = edit(t.id)
      i = index_at(t.id, x, y)
      case clicks
      when 1
        e.cursor = i
        e.anchor = i if mods & LibSDL::KMOD_SHIFT == 0
        @drag = t.id
      when 2
        e.anchor, e.cursor = word_at(input_text(t.id), i)
      else
        e.anchor = 0
        e.cursor = input_text(t.id).size
      end
      update_input(t.id)
    end
  end

  def mouse_up(x : Int32, y : Int32, button : Int32 = LibSDL::BUTTON_LEFT)
    t = hit(x, y)
    log "mouse up button #{button} at (#{x},#{y}) on #{t.try(&.id) || "-"}"
    emit MouseEvent.new(:up, x, y, t.try(&.id), button)
    return unless button == LibSDL::BUTTON_LEFT
    @drag = nil
    pressed = @pressed || return
    @pressed = nil
    attr!(node(pressed.id), "data-pressed", nil)
    activate(pressed) if t == pressed
  end

  def wheel(dy : Int32)
    t = hit(*@mouse)
    log "wheel #{dy} at #{@mouse} on #{t.try(&.id) || "-"}"
    emit MouseEvent.new(:wheel, @mouse[0], @mouse[1], t.try(&.id), wheel: dy)
    t || return
    table = @tables[t.widget]? || return
    table.offset -= dy
    clamp(table)
    refresh_table(t.widget)
  end

  def text_input(text : String)
    event = emit(KeyEvent.new(:text, "", 0, 0, text))
    log "#{event}#{event.handled ? " (handled by app)" : ""}"
    return if event.handled
    id = @focus || return
    replace_selection(id, text)
  end

  def key_up(sym : Int32, mods : Int32 = 0)
    log emit(KeyEvent.new(:up, key_name(sym), sym, mods)).to_s
  end

  def key_down(sym : Int32, mods : Int32 = 0)
    event = emit(KeyEvent.new(:down, key_name(sym), sym, mods))
    log "#{event} (sym 0x#{sym.to_s(16)}, mods 0x#{mods.to_s(16)})#{event.handled ? " (handled by app)" : ""}"
    return if event.handled
    return if (id = @focus) && edit_key(id, sym, mods)
    case sym
    when KEY_ESCAPE
      close_dropdown
      blur
    when KEY_RETURN, KEY_KP_ENTER
      blur
    when KEY_TAB
      if (id = @focus) && (i = @inputs.index(id))
        focus(@inputs[(i + 1) % @inputs.size])
      end
    end
  end

  # Editing keys of the focused input; returns false for keys it does not handle.
  private def edit_key(id : String, sym : Int32, mods : Int32) : Bool
    ctrl = mods & LibSDL::KMOD_CTRL != 0
    shift = mods & LibSDL::KMOD_SHIFT != 0
    text = input_text(id)
    e = edit(id)
    from, to = selection(e)
    case sym
    when KEY_LEFT
      target = if from != to && !shift
                 from
               else
                 ctrl ? word_start(text, e.cursor - 1) : e.cursor - 1
               end
      move_cursor(id, target, shift)
    when KEY_RIGHT
      target = if from != to && !shift
                 to
               else
                 ctrl ? word_end(text, e.cursor + 1) : e.cursor + 1
               end
      move_cursor(id, target, shift)
    when KEY_HOME
      move_cursor(id, 0, shift)
    when KEY_END
      move_cursor(id, text.size, shift)
    when KEY_BACKSPACE
      if from == to
        return true if from == 0
        e.anchor = ctrl ? word_start(text, from - 1) : from - 1
        e.cursor = from
      end
      replace_selection(id, "")
    when KEY_DELETE
      if from == to
        return true if to == text.size
        e.anchor = from
        e.cursor = ctrl ? word_end(text, to + 1) : to + 1
      end
      replace_selection(id, "")
    when 'a'.ord
      return false unless ctrl
      e.anchor = 0
      e.cursor = text.size
      update_input(id)
    when 'c'.ord, 'x'.ord
      return false unless ctrl
      self.clipboard = text[from...to] if from != to
      replace_selection(id, "") if sym == 'x'.ord && from != to
    when 'v'.ord
      return false unless ctrl
      replace_selection(id, clipboard.gsub(/[\r\n\t]+/, " "))
    else
      return false
    end
    true
  end

  # --- Headless helpers (tests, screenshots) ----------------------------------------------------

  def resize(@width : Int32, @height : Int32)
    @dirty = true
  end

  def click(id : String)
    x, y = center(id)
    click_at(x, y)
  end

  def click_at(x : Int32, y : Int32)
    mouse_move(x, y)
    mouse_down(x, y)
    mouse_up(x, y)
  end

  def type(text : String)
    text_input(text)
  end

  def press_key(sym : Int32, mods : Int32 = 0)
    key_down(sym, mods)
    key_up(sym, mods)
  end

  def scroll(id : String, dy : Int32)
    x, y = center(id)
    mouse_move(x, y)
    wheel(dy)
  end

  # Writes the headless canvas (updated with partial redraws, exactly like the window) to a PNG.
  def render_png(path : String)
    ensure_fresh
    LibCairo.surface_write_to_png(@canvas, path)
  end

  # Number of pixels where the partially-redrawn canvas differs from a fresh full render (should be 0).
  def partial_redraw_errors : Int32
    ensure_fresh
    full = LibCairo.image_surface_create(LibCairo::FORMAT_RGB24, @width, @height)
    draw(full)
    stride = LibCairo.image_surface_get_stride(full)
    a = LibCairo.image_surface_get_data(@canvas).as(UInt32*)
    b = LibCairo.image_surface_get_data(full).as(UInt32*)
    errors = 0
    @height.times do |y|
      @width.times { |x| errors += 1 if a[y * stride // 4 + x] != b[y * stride // 4 + x] }
    end
    LibCairo.surface_destroy(full)
    errors
  end

  # --- Widget setup -----------------------------------------------------------------------------

  private def setup(n : XML::Node)
    if has_class?(n, "button")
      id = register(n)
      @targets << Target.new(id, :button, id)
    elsif has_class?(n, "checkbox")
      id = register(n)
      @targets << Target.new(id, :checkbox, id)
    elsif has_class?(n, "radio")
      id = register(n, "#{n["data-group"]?}-#{n["data-value"]?}")
      @targets << Target.new(id, :radio, id)
    elsif has_class?(n, "input")
      id = register(n)
      @inputs << id
      @targets << Target.new(id, :input, id)
      mark_empty(n)
    elsif has_class?(n, "dropdown")
      setup_dropdown(n)
    elsif has_class?(n, "table")
      setup_table(n)
    end
  end

  private def setup_dropdown(n)
    id = register(n)
    field = find(n, "field") || raise ArgumentError.new("dropdown #{id}: needs a child with class=\"field\"")
    menu = find(n, "menu") || raise ArgumentError.new("dropdown #{id}: needs a child with class=\"menu\"")
    @targets << Target.new(register(field, "#{id}-field"), :dropdown_field, id)
    @targets << Target.new(register(menu, "#{id}-menu"), :dropdown_menu, id)
    options = menu.xpath_nodes(".//*[#{cls("option")}]").to_a
    options.each_with_index do |o, i|
      @targets << Target.new(register(o, "#{id}-#{o["data-value"]?}"), :dropdown_option, id, i)
    end
    @options[id] = options
    initial = n["data-value"]? || options.first?.try { |o| o["data-value"]? }
    select_option(n, initial) if initial
  end

  private def setup_table(n)
    id = register(n)
    @targets << Target.new(id, :table_area, id)
    headers = n.xpath_nodes(".//*[#{cls("th")}]").to_a
    headers.each_with_index do |h, j|
      @targets << Target.new(register(h, "#{id}-col#{j}"), :table_header, id, j)
    end

    template = find(n, "row") || raise ArgumentError.new("table #{id}: needs a row template with class=\"row\"")
    count = (n["data-rows"]? || "5").to_i
    height = (n["data-row-height"]? || "30").to_f
    base = template["transform"]? || ""
    slots = [template]
    (1...count).each do |i|
      copy = clone_after(slots.last)
      copy["transform"] = "#{base} translate(0 #{height * i})".strip
      slots << copy
    end
    slots.each_with_index do |s, i|
      @targets << Target.new(register(s, "#{id}-row#{i}"), :table_row, id, i)
    end

    cells = slots.map { |s| s.xpath_nodes(".//*[#{cls("cell")}]").to_a }
    track = find(n, "track").try { |t| {t["y"].to_f, t["height"].to_f} }
    @tables[id] = Table.new(slots, cells, headers, headers.map(&.content), find(n, "thumb"), track)
    refresh_table(id)
  end

  private def register(n : XML::Node, fallback : String? = nil) : String
    id = n["id"]? || (n["id"] = fallback || "_w#{@auto_id += 1}")
    @nodes[id] = n
    id
  end

  private def clone_after(n : XML::Node) : XML::Node
    copy = LibXML.xmlCopyNode(n.to_unsafe, 1)
    LibXML.xmlAddNextSibling(n.to_unsafe, copy)
    XML::Node.new(copy, n.document)
  end

  # --- Widget behaviour -------------------------------------------------------------------------

  private def activate(t : Target)
    log "activate #{t.kind} #{t.id}"
    case t.kind
    when .button?
      @on_click[t.id]?.try &.call
    when .checkbox?
      checked = !checked?(t.id)
      set_checked(t.id, checked)
      fire_change(t.id, checked.to_s)
    when .radio?
      n = node(t.id)
      group = n["data-group"]? || return
      check_radio(group, n["data-value"]? || "")
      fire_change(group, value(group))
    when .input?
      focus(t.id)
    when .dropdown_field?
      @open == t.widget ? close_dropdown : open_dropdown(t.widget)
    when .dropdown_option?
      value = @options[t.widget][t.index]["data-value"]? || return
      select_option(node(t.widget), value)
      close_dropdown
      fire_change(t.widget, value)
    when .table_header?
      sort_by_column(t.widget, t.index)
    when .table_row?
      table = @tables[t.widget]
      row = table.rows[table.offset + t.index]? || return
      table.selected = row
      refresh_table(t.widget)
      @on_select[t.widget]?.try &.call(row)
    end
  end

  private def fire_change(id, value)
    log "change #{id} = #{value.inspect}"
    @on_change[id]?.try &.call(value)
  end

  private def emit(event : MouseEvent)
    @on_mouse.each &.call(event)
  end

  private def emit(event : KeyEvent) : KeyEvent
    @on_key.each &.call(event)
    event
  end

  private def key_name(sym) : String
    String.new(LibSDL.get_key_name(sym))
  end

  # Gives keyboard focus to a text input, with the caret at the end of its text.
  def focus(id : String)
    return if @focus == id
    blur
    @focus = id
    attr!(node(id), "data-focused", "true")
    e = edit(id)
    e.cursor = e.anchor = input_text(id).size
    update_input(id)
  end

  private def blur
    id = @focus || return
    attr!(node(id), "data-focused", nil)
    @focus = nil
    @drag = nil
    e = edit(id)
    e.anchor = e.cursor # drop the selection
    update_input(id)
  end

  # --- Text editing -----------------------------------------------------------------------------

  private def edit(id : String) : EditState
    @edits[id] ||= EditState.new
  end

  private def input_text(id : String) : String
    input_value(node(id)).content
  end

  private def selection(e : EditState) : {Int32, Int32}
    {Math.min(e.cursor, e.anchor), Math.max(e.cursor, e.anchor)}
  end

  private def move_cursor(id : String, to : Int32, extend_selection : Bool)
    e = edit(id)
    e.cursor = to.clamp(0, input_text(id).size)
    e.anchor = e.cursor unless extend_selection
    update_input(id)
  end

  # Replaces the selection (or inserts at the caret) and fires on_change.
  private def replace_selection(id : String, insert : String)
    text = input_text(id)
    e = edit(id)
    from, to = selection(e)
    return if from == to && insert.empty?
    updated = text[0, from] + insert + text[to..]
    n = node(id)
    text!(input_value(n), updated)
    mark_empty(n)
    e.cursor = e.anchor = from + insert.size
    update_input(id)
    fire_change(id, updated)
  end

  # Word boundaries around character index i (words are runs of non-space characters).
  private def word_start(text : String, i : Int32) : Int32
    i = i.clamp(0, text.size)
    while i > 0 && text[i - 1].whitespace?
      i -= 1
    end
    while i > 0 && !text[i - 1].whitespace?
      i -= 1
    end
    i
  end

  # The word touching caret index i (the character after it, else the one before), as {start, end}.
  private def word_at(text : String, i : Int32) : {Int32, Int32}
    pos = if i < text.size && !text[i].whitespace?
            i
          elsif i > 0 && !text[i - 1].whitespace?
            i - 1
          end
    return {i, i} unless pos
    from, to = pos, pos + 1
    while from > 0 && !text[from - 1].whitespace?
      from -= 1
    end
    while to < text.size && !text[to].whitespace?
      to += 1
    end
    {from, to}
  end

  private def word_end(text : String, i : Int32) : Int32
    i = i.clamp(0, text.size)
    while i < text.size && text[i].whitespace?
      i += 1
    end
    while i < text.size && !text[i].whitespace?
      i += 1
    end
    i
  end

  # Character index nearest to a window point inside an input.
  private def index_at(id : String, x : Int32, y : Int32) : Int32
    ux, _ = to_svg(x, y)
    ux += edit(id).scroll
    centers = caret_centers(id)
    (0...centers.size).min_by { |i| (centers[i] - ux).abs }
  end

  # Positions the caret and selection rectangles and scrolls long text so the caret stays visible.
  private def update_input(id : String)
    n = node(id)
    e = edit(id)
    size = input_text(id).size
    e.cursor = e.cursor.clamp(0, size)
    e.anchor = e.anchor.clamp(0, size)
    centers = caret_centers(id)
    caret_x = centers[e.cursor]
    if box = find(n, "box")
      left = box["x"].to_f + 6
      right = box["x"].to_f + box["width"].to_f - 6
      e.scroll = caret_x - right if caret_x - e.scroll > right
      e.scroll = caret_x - left if caret_x - e.scroll < left
      e.scroll = e.scroll.clamp(0.0, Math.max(0.0, centers.last - right))
    else
      left, right = -Float64::INFINITY, Float64::INFINITY
    end
    attr!(input_value(n), "dx", e.scroll > 0 ? (-e.scroll).round(2).to_s : nil)
    if (caret = find(n, "caret")) && caret.name == "rect"
      width = caret["width"]?.try(&.to_f?) || 1.5
      attr!(caret, "x", (caret_x - e.scroll - width / 2).round(2).to_s)
    end
    if sel = find(n, "selection")
      from, to = selection(e)
      if from == to || @focus != id
        attr!(sel, "width", "0")
      else
        x0 = Math.max(centers[from] - e.scroll, left - 6)
        x1 = Math.min(centers[to] - e.scroll, right + 6)
        attr!(sel, "x", x0.round(2).to_s)
        attr!(sel, "width", Math.max(0.0, x1 - x0).round(2).to_s)
      end
    end
  end

  # X position (SVG units, unscrolled) of the caret before each character and after the last one.
  # librsvg gives no per-glyph geometry, so this measures copies of the input's <text> element,
  # one per caret position holding the text before it plus "|", in a throwaway parse of the
  # document: the bar's centre is the caret position. Copies are raw libxml nodes (never wrapped
  # by Crystal's XML module), freed right after serializing.
  private def caret_centers(id : String) : Array(Float64)
    e = edit(id)
    text = input_text(id)
    if (centers = e.centers) && e.centers_text == text
      return centers
    end
    text_el = input_value(node(id)).parent || return [0.0]
    chars = text.chars
    copies = [] of LibXML::Node*
    prev = text_el.to_unsafe
    (0..chars.size).each do |i|
      copy = LibXML.xmlCopyNode(text_el.to_unsafe, 1)
      LibXML.xmlUnsetProp(copy, "clip-path")
      LibXML.xmlSetProp(copy, "id", "__caret#{i}")
      prefix = chars[0, i].join.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;")
      LibXML.xmlNodeSetContent(copy, "#{prefix}|")
      LibXML.xmlAddNextSibling(prev, copy)
      copies << copy
      prev = copy
    end
    svg = @doc.to_xml
    copies.each do |copy|
      LibXML.xmlUnlinkNode(copy)
      LibXML.xmlFreeNode(copy)
    end

    error = Pointer(LibGObject::GError).null
    handle = LibRsvg.handle_new_from_data(svg.to_unsafe, svg.bytesize, pointerof(error))
    raise_gerror("measure text", error) if handle.null?
    bar = geometry(handle, "__caret0")
    bar_width = bar.try(&.width) || 1.0
    fallback = (text_el["x"]?.try(&.to_f?) || 0.0) + bar_width / 2
    centers = (0..chars.size).map do |i|
      geometry(handle, "__caret#{i}").try { |r| r.x + r.width - bar_width / 2 } || fallback
    end
    LibGObject.object_unref(handle)
    e.centers = centers
    e.centers_text = text
    centers
  end

  private def clipboard : String
    return @clipboard if @window.null? || LibSDL.has_clipboard_text == 0
    ptr = LibSDL.get_clipboard_text
    return "" if ptr.null?
    text = String.new(ptr)
    LibSDL.free(ptr.as(Void*))
    text
  end

  private def clipboard=(text : String)
    @clipboard = text
    LibSDL.set_clipboard_text(text) unless @window.null?
  end

  private def input_value(n) : XML::Node
    find(n, "value") || raise ArgumentError.new("input #{n["id"]?}: needs a child with class=\"value\"")
  end

  private def mark_empty(n)
    attr!(n, "data-empty", input_value(n).content.empty?.to_s)
  end

  private def radios(group)
    @doc.xpath_nodes("//*[#{cls("radio")} and @data-group='#{group}']").to_a
  end

  private def check_radio(group, value)
    radios(group).each { |r| attr!(r, "data-checked", (r["data-value"]? == value).to_s) }
  end

  private def open_dropdown(id)
    close_dropdown
    @open = id
    attr!(node(id), "data-open", "true")
  end

  private def close_dropdown
    id = @open || return
    attr!(node(id), "data-open", nil)
    @open = nil
    if (h = @hover) && h.widget == id
      attr!(node(h.id), "data-hover", nil)
      @hover = nil
    end
  end

  private def select_option(dropdown, value)
    options = @options[dropdown["id"]]
    option = options.find { |o| o["data-value"]? == value } || return
    attr!(dropdown, "data-value", value)
    find(dropdown, "label").try { |l| text!(l, option.xpath_node(".//*[local-name()='text']").try(&.content) || value) }
    options.each { |o| attr!(o, "data-selected", o["data-value"]? == value ? "true" : nil) }
  end

  private def table(id) : Table
    @tables[id]? || raise ArgumentError.new("no table with id=#{id.inspect}")
  end

  private def sort_by_column(id, col)
    t = table(id)
    if t.sort_col == col
      t.sort_desc = !t.sort_desc
    else
      t.sort_col = col
      t.sort_desc = false
    end
    sort!(t)
    t.selected.try { |row| scroll_to(t, row) }
    refresh_table(id)
  end

  private def sort!(t)
    col = t.sort_col || return
    t.rows.sort_by! { |r| (r[col]? || "").downcase }
    t.rows.reverse! if t.sort_desc
  end

  private def scroll_to(t, row)
    i = t.rows.index { |r| r.same?(row) } || return
    if i < t.offset
      t.offset = i
    elsif i >= t.offset + t.slots.size
      t.offset = i - t.slots.size + 1
    end
    clamp(t)
  end

  private def clamp(t)
    t.offset = t.offset.clamp(0, Math.max(0, t.rows.size - t.slots.size))
  end

  private def refresh_table(id)
    t = table(id)
    t.slots.each_with_index do |slot, i|
      row = t.rows[t.offset + i]?
      attr!(slot, "data-empty", row ? nil : "true")
      attr!(slot, "data-odd", row && (t.offset + i).odd? ? "true" : nil)
      attr!(slot, "data-selected", row && t.selected.try(&.same?(row)) ? "true" : nil)
      t.cells[i].each_with_index { |c, j| text!(c, row.try { |r| r[j]? } || "") }
    end
    t.headers.each_with_index do |h, j|
      arrow = t.sort_col == j ? (t.sort_desc ? " ▼" : " ▲") : ""
      text!(h, t.labels[j] + arrow)
    end
    if (thumb = t.thumb) && (track = t.track)
      total, visible = t.rows.size, t.slots.size
      if total <= visible
        attr!(thumb, "display", "none")
      else
        track_y, track_h = track
        h = Math.max(track_h * visible / total, 16.0)
        attr!(thumb, "display", nil)
        attr!(thumb, "height", h.round(1).to_s)
        attr!(thumb, "y", (track_y + (track_h - h) * t.offset / (total - visible)).round(1).to_s)
      end
    end
  end

  # --- DOM helpers ------------------------------------------------------------------------------

  private def cls(c)
    "contains(concat(' ', normalize-space(@class), ' '), ' #{c} ')"
  end

  private def has_class?(n, c)
    (n["class"]? || "").split.includes?(c)
  end

  private def find(n, c) : XML::Node?
    n.xpath_node(".//*[#{cls(c)}]")
  end

  # Attributes that can move, show or hide things, so widget bounds must be re-measured.
  LAYOUT_ATTRS = %w(data-open data-empty display transform x y width height)

  private def attr!(n : XML::Node, name : String, value : String?)
    return if n[name]? == value
    value ? (n[name] = value) : n.delete(name)
    damage(n)
    @layout_dirty = true if LAYOUT_ATTRS.includes?(name)
  end

  private def text!(n : XML::Node, text : String)
    return if n.content == text
    n.content = text.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;") # libxml parses entities here
    id = damage(n)
    @layout_dirty = true if id.nil? || @targets.any? { |t| t.id == id }
  end

  # Marks the nearest element with an id around `n` for redrawing: its area in the current frame
  # now, its area in the next frame when that is parsed. Without such an element, redraw everything.
  # Assumes CSS state selectors only style the element itself and its descendants.
  private def damage(n : XML::Node) : String?
    @dirty = true
    id = owner_id(n)
    if id.nil? || @handle.null?
      @full_redraw = true
    elsif !@full_redraw
      @damaged << id
      (@boxes.try(&.[id]?) || geometry(@handle, id)).try { |r| @damage << r }
    end
    id
  end

  private def owner_id(n : XML::Node) : String?
    node = n
    while node && node.element?
      return nil if node.parent.try(&.document?) # the root <svg>
      if id = node["id"]?
        return id
      end
      node = node.parent
    end
    nil
  end

  # --- Rendering and hit-testing ----------------------------------------------------------------

  private def dispatch(e : UInt8*)
    case e.as(UInt32*).value
    when LibSDL::QUIT
      @running = false
    when LibSDL::WINDOWEVENT
      @dirty = true
      @full_redraw = true
    when LibSDL::MOUSEMOTION
      mouse_move(i32(e, 20), i32(e, 24))
    when LibSDL::MOUSEBUTTONDOWN
      mouse_down(i32(e, 20), i32(e, 24), e[16].to_i, e[18].to_i, LibSDL.get_mod_state)
    when LibSDL::MOUSEBUTTONUP
      mouse_up(i32(e, 20), i32(e, 24), e[16].to_i)
    when LibSDL::MOUSEWHEEL
      wheel(i32(e, 20))
    when LibSDL::KEYDOWN
      key_down(i32(e, 20), (e + 24).as(UInt16*).value.to_i)
    when LibSDL::KEYUP
      key_up(i32(e, 20), (e + 24).as(UInt16*).value.to_i)
    when LibSDL::TEXTINPUT
      text_input(String.new(e + 12))
    end
  end

  private def i32(e : UInt8*, offset : Int32) : Int32
    (e + offset).as(Int32*).value
  end

  private def update_cursor
    kind = @hover.try(&.kind)
    cursor = kind.try(&.input?) ? 1 : (kind.try(&.clickable?) ? 2 : 0)
    return if cursor == @cursor
    @cursor = cursor
    LibSDL.set_cursor(@cursors[cursor])
  end

  private def draw_window
    surface = LibSDL.get_window_surface(@window).value
    if {surface.w, surface.h} != {@width, @height}
      log "window #{surface.w}x#{surface.h} (#{(Math.min(surface.w / view_box[2], surface.h / view_box[3])).round(2)}x)"
      @full_redraw = true
    end
    @width, @height = surface.w, surface.h
    cairo_surface = LibCairo.image_surface_create_for_data(surface.pixels.as(UInt8*), LibCairo::FORMAT_RGB24, surface.w, surface.h, surface.pitch)
    rects = nil
    render_time = Time.measure { rects = draw(cairo_surface, partial: true) }
    LibCairo.surface_destroy(cairo_surface)
    present_time = Time.measure do
      if r = rects
        LibSDL.update_window_surface_rects(@window, r.to_unsafe, r.size) unless r.empty?
      else
        LibSDL.update_window_surface(@window)
      end
    end
    @frames += 1
    area = rects ? "#{rects.size} rects, #{rects.sum { |r| r.w.to_i64 * r.h }} px" : "full #{@width}x#{@height}"
    log "frame #{@frames}: #{area}, render #{render_time.total_milliseconds.round(1)} ms, present #{present_time.total_milliseconds.round(1)} ms"
  end

  # Window-pixel rectangle covering an SVG-unit box, with a margin for antialiasing and strokes.
  private def window_rect(b : LibRsvg::Rectangle) : LibSDL::Rect
    x0, y0 = to_window(b.x, b.y)
    x1, y1 = to_window(b.x + b.width, b.y + b.height)
    left, top = Math.max(x0.floor.to_i - 3, 0), Math.max(y0.floor.to_i - 3, 0)
    right, bottom = Math.min(x1.ceil.to_i + 3, @width), Math.min(y1.ceil.to_i + 3, @height)
    LibSDL::Rect.new(x: left, y: top, w: Math.max(right - left, 0), h: Math.max(bottom - top, 0))
  end

  private def geometry(handle, id) : LibRsvg::Rectangle?
    vx, vy, vw, vh = view_box
    viewport = LibRsvg::Rectangle.new(x: vx, y: vy, width: vw, height: vh)
    ink = LibRsvg::Rectangle.new
    logical = LibRsvg::Rectangle.new
    error = Pointer(LibGObject::GError).null
    if LibRsvg.handle_get_geometry_for_layer(handle, "##{id}", pointerof(viewport), pointerof(ink), pointerof(logical), pointerof(error)) == 0
      LibGObject.error_free(error)
      return nil
    end
    ink.width > 0 && ink.height > 0 ? ink : nil
  end

  private def ensure_fresh
    return unless @dirty || @handle.null? || (@window.null? && @canvas.null?)
    if @window.null?
      if @canvas.null? || @canvas_size != {@width, @height}
        LibCairo.surface_destroy(@canvas) unless @canvas.null?
        @canvas = LibCairo.image_surface_create(LibCairo::FORMAT_RGB24, @width, @height)
        @canvas_size = {@width, @height}
        @full_redraw = true
      end
      draw(@canvas, partial: true)
    else
      draw_window
    end
  end

  # Re-parses the DOM into a librsvg handle and paints it, scaled to fit the viewport.
  # With `partial`, painting is clipped to the damaged areas, which are returned as window rects
  # (nil means everything was painted).
  private def draw(cairo_surface, partial = false) : Array(LibSDL::Rect)?
    svg = @doc.to_xml
    error = Pointer(LibGObject::GError).null
    handle = LibRsvg.handle_new_from_data(svg.to_unsafe, svg.bytesize, pointerof(error))
    raise_gerror("parse SVG", error) if handle.null?

    rects = nil
    if partial && !@full_redraw
      boxes = @damage + @damaged.compact_map { |id| geometry(handle, id) }
      rects = boxes.map { |b| window_rect(b) }.reject { |r| r.w == 0 || r.h == 0 }
    end
    LibGObject.object_unref(@handle) unless @handle.null?
    @handle = handle
    @dirty = false
    @full_redraw = false
    @damage.clear
    @damaged.clear
    if @layout_dirty
      @boxes = nil
      @layout_dirty = false
    end

    cr = LibCairo.create(cairo_surface)
    if rects
      rects.each { |r| LibCairo.rectangle(cr, r.x, r.y, r.w, r.h) }
      LibCairo.clip(cr)
    end
    LibCairo.set_source_rgb(cr, *@background)
    LibCairo.paint(cr)
    viewport = self.viewport
    raise_gerror("render SVG", error) if LibRsvg.handle_render_document(@handle, cr, pointerof(viewport), pointerof(error)) == 0
    LibCairo.destroy(cr)
    LibCairo.surface_flush(cairo_surface)
    rects
  end

  # Bounds of every visible target in SVG user units (hidden ones, e.g. a closed menu, have no
  # extent). librsvg reports these in user units whatever the viewport, so they only change when the
  # document changes, never when the window is resized.
  private def measure : Hash(String, LibRsvg::Rectangle)
    boxes = {} of String => LibRsvg::Rectangle
    started = Time.instant
    @targets.each { |t| geometry(@handle, t.id).try { |r| boxes[t.id] = r } }
    log "measured #{boxes.size}/#{@targets.size} visible targets in #{(Time.instant - started).total_milliseconds.round(1)} ms"
    boxes
  end

  # Topmost target (last in document order) whose bounds contain the window point.
  # In a window this tests against the frame currently on screen, so a burst of mouse events
  # costs no re-rendering; the loop redraws once after the burst.
  private def hit(x, y) : Target?
    @window.null? ? ensure_fresh : (ensure_fresh if @handle.null?)
    boxes = @boxes ||= measure
    ux, uy = to_svg(x, y)
    @targets.reverse_each do |t|
      if (r = boxes[t.id]?) && ux >= r.x && ux < r.x + r.width && uy >= r.y && uy < r.y + r.height
        return t
      end
    end
    nil
  end

  private def center(id) : {Int32, Int32}
    ensure_fresh
    r = (@boxes ||= measure)[id]? || raise ArgumentError.new("#{id} is not a visible widget")
    x, y = to_window(r.x + r.width / 2, r.y + r.height / 2)
    {x.to_i, y.to_i}
  end

  # The viewBox (or 0 0 width height), which librsvg fits into the window centred, aspect kept.
  private def view_box : {Float64, Float64, Float64, Float64}
    @view_box ||= begin
      root = @doc.first_element_child
      box = (root.try(&.["viewBox"]?) || "").split(/[\s,]+/).compact_map(&.to_f?)
      if box.size == 4 && box[2] > 0 && box[3] > 0
        {box[0], box[1], box[2], box[3]}
      else
        w, h = svg_size
        {0.0, 0.0, w, h}
      end
    end
  end

  # Scale and offset that map SVG user units onto the window (preserveAspectRatio xMidYMid meet).
  private def fit : {Float64, Float64, Float64}
    vx, vy, vw, vh = view_box
    s = Math.min(@width / vw, @height / vh)
    {s, (@width - vw * s) / 2 - vx * s, (@height - vh * s) / 2 - vy * s}
  end

  private def to_svg(x, y) : {Float64, Float64}
    s, ox, oy = fit
    {(x - ox) / s, (y - oy) / s}
  end

  private def to_window(ux, uy) : {Float64, Float64}
    s, ox, oy = fit
    {ux * s + ox, uy * s + oy}
  end

  private def log(message : String)
    return unless @debug
    STDERR.puts "[svgui #{(Time.instant - @started).total_milliseconds.round(1).to_s.rjust(9)} ms] #{message}"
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
