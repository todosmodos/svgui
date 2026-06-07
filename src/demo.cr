require "./svg_ui"

# The whole UI lives in ui.svg (embedded at compile time); this file only wires behaviour to ids.
ui = SvgUi.new({{ read_file("#{__DIR__}/ui.svg") }})

ui.set_rows("people", [
  ["Olena Kovalenko", "Ukraine", "Admin", "yes"],
  ["Lukas Becker", "Germany", "Editor", "yes"],
  ["Camille Martin", "France", "Viewer", "no"],
  ["Mateo García", "Spain", "Editor", "yes"],
  ["Emily Johnson", "United States", "Viewer", "yes"],
  ["Taras Shevchuk", "Ukraine", "Viewer", "no"],
  ["Anna Schmidt", "Germany", "Admin", "yes"],
  ["Lucía Fernández", "Spain", "Viewer", "no"],
  ["Hugo Dubois", "France", "Editor", "yes"],
])

status = ->(text : String) { ui.set_text("status", text) }

add_person = -> do
  name = ui.value("name").strip
  if name.empty?
    status.call("Type a name first.")
    ui.focus("name")
  else
    ui.add_row("people", [name, ui.label("country"), ui.value("role").capitalize, ui.checked?("active") ? "yes" : "no"])
    ui.set_value("name", "")
    status.call("Added #{name}#{ui.checked?("newsletter") ? " (newsletter)" : ""}.")
  end
  nil
end

delete_selected = -> do
  if row = ui.selected_row("people")
    ui.remove_row("people", row)
    status.call("Deleted #{row[0]}.")
  else
    status.call("Select a row first.")
  end
  nil
end

# Widgets
ui.on_click("add") { add_person.call }
ui.on_click("delete") { delete_selected.call }
ui.on_click("quit") { ui.quit }
ui.on_click("clear") do
  ui.set_value("name", "")
  ui.set_value("country", "ua")
  ui.set_value("role", "viewer")
  ui.set_checked("active", true)
  ui.set_checked("newsletter", false)
  status.call("Form cleared.")
end
ui.on_change("country") { |v| status.call("Country: #{ui.label("country")} (#{v})") }
ui.on_change("role") { |v| status.call("Role: #{v}") }
ui.on_change("active") { |v| status.call("Active: #{v}") }
ui.on_change("newsletter") { |v| status.call("Newsletter: #{v}") }
ui.on_select("people") { |row| status.call("Selected: #{row.join(" · ")}") }

# Raw mouse and keyboard events
ui.on_mouse do |e|
  text = "mouse #{e.action.to_s.downcase} (#{e.x},#{e.y})"
  text += " button #{e.button}" if e.button > 0
  text += " wheel #{e.wheel}" if e.wheel != 0
  ui.set_text("events", "#{text} on #{e.target || "-"}")
end

ui.on_key do |e|
  ui.set_text("events", "key #{e}")
  next unless e.action.down?
  e.handled = true
  if e.ctrl? && e.key == "Q"
    ui.quit
  elsif e.ctrl? && e.key == "N"
    ui.focus("name")
  elsif e.key == "Return" && ui.typing?
    add_person.call
  elsif !ui.typing? && e.key == "Delete"
    delete_selected.call
  elsif !ui.typing? && e.key == "Up"
    ui.select_index("people", (ui.selected_index("people") || 0) - 1)
  elsif !ui.typing? && e.key == "Down"
    ui.select_index("people", (ui.selected_index("people") || -1) + 1)
  else
    e.handled = false # let widgets handle it (typing, Backspace, Tab, Escape)
  end
end

selftest = false
scale = nil
ARGV.each do |arg|
  case arg
  when "--debug"    then ui.debug = true
  when "--selftest" then selftest = true
  when /^--scale=(.+)$/
    scale = $1.to_f? || abort "--scale needs a number, e.g. --scale=2"
  when "--help", "-h"
    puts <<-HELP
      Usage: demo [--debug] [--scale=N] [--selftest]
        --debug     print events, hover changes, widget actions and frame timings to stderr
        --scale=N   UI scale (default: $SVGUI_SCALE, else Xft.dpi / 96, else $GDK_SCALE, else 1)
        --selftest  run headless checks, write PNG screenshots to the current directory
      HELP
    exit
  else
    abort "unknown option #{arg} (see --help)"
  end
end

if selftest
  # Headless: drive the UI through the same input functions the window uses, check state, save screenshots.
  failures = 0
  check = ->(what : String, ok : Bool) { puts "#{ok ? "ok  " : "FAIL"}  #{what}"; failures += 1 unless ok }
  first_name = -> { ui.node("people-row0").xpath_node(".//*[local-name()='text']").try(&.content) }
  quit_clicked = false
  ui.on_click("quit") { quit_clicked = true }
  ui.resize(640, 610)
  ui.render_png("1-initial.png")
  redraw_ok = ->(where : String) { errors = ui.partial_redraw_errors; check.call("partial redraw == full render: #{where}#{errors > 0 ? " (#{errors} px differ)" : ""}", errors == 0) }

  ui.click("country-field")
  check.call("dropdown opens", ui.node("country")["data-open"]? == "true")
  ui.mouse_move(*{520, 166})
  ui.render_png("2-dropdown-open.png")
  redraw_ok.call("dropdown opened, option hovered")
  ui.click_at(560, 241) # the Quit button lies under the open menu here
  check.call("open menu shields the Quit button under it", !quit_clicked && ui.node("country")["data-open"]? == "true")
  ui.click("country-de")
  check.call("dropdown option selected", ui.value("country") == "de" && ui.label("country") == "Germany")
  check.call("dropdown closes", ui.node("country")["data-open"]?.nil?)
  ui.click("quit")
  check.call("button click (menu closed again)", quit_clicked)

  ui.click("role-admin")
  check.call("radio selects", ui.value("role") == "admin")
  ui.click("newsletter")
  ui.click("active")
  check.call("checkboxes toggle", ui.checked?("newsletter") && !ui.checked?("active"))

  ui.click("name")
  ui.type("Tom & Jerryy")
  ui.press_key(SvgUi::KEY_BACKSPACE)
  check.call("input typing + backspace", ui.typing? && ui.value("name") == "Tom & Jerry")
  redraw_ok.call("typing")
  ui.press_key(SvgUi::KEY_RETURN) # on_key: Return while typing adds the person
  last = ui.rows("people").last
  check.call("Return adds row from the form", last == ["Tom & Jerry", "Germany", "Admin", "no"] && ui.selected_row("people") == last)
  check.call("input cleared after add", ui.value("name") == "")

  # Caret movement, selection, clipboard (the input is still focused and empty)
  ctrl, shift = LibSDL::KMOD_CTRL, LibSDL::KMOD_SHIFT
  ui.type("Tom & Jerry")
  ui.press_key(SvgUi::KEY_HOME)
  ui.type("Mr ")
  check.call("Home + typing inserts at the start", ui.value("name") == "Mr Tom & Jerry")
  ui.press_key(SvgUi::KEY_END)
  ui.press_key(SvgUi::KEY_LEFT, ctrl | shift)
  ui.press_key('x'.ord, ctrl)
  check.call("Ctrl+Shift+Left selects a word, Ctrl+X cuts it", ui.value("name") == "Mr Tom & ")
  ui.press_key(SvgUi::KEY_LEFT)
  ui.press_key(SvgUi::KEY_LEFT)
  ui.press_key(SvgUi::KEY_DELETE)
  check.call("Left + Delete removes the character after the caret", ui.value("name") == "Mr Tom  ")
  ui.press_key(SvgUi::KEY_END)
  ui.press_key('v'.ord, ctrl)
  check.call("Ctrl+V pastes at the caret", ui.value("name") == "Mr Tom  Jerry")
  ui.press_key(SvgUi::KEY_BACKSPACE, ctrl)
  check.call("Ctrl+Backspace deletes a word", ui.value("name") == "Mr Tom  ")
  ui.click_at(305, 89) # right end of the box
  ui.type("!")
  check.call("click places the caret (end)", ui.value("name") == "Mr Tom  !")
  ui.click_at(116, 89) # left end of the box
  ui.type("¡")
  check.call("click places the caret (start)", ui.value("name") == "¡Mr Tom  !")
  ui.mouse_down(132, 89, clicks: 2) # double-click a word
  ui.mouse_up(132, 89)
  ui.type("Dr")
  check.call("double-click selects a word", ui.value("name") == "Dr Tom  !")
  ui.mouse_move(116, 89) # drag-select everything
  ui.mouse_down(116, 89)
  ui.mouse_move(300, 89)
  ui.mouse_up(300, 89)
  ui.render_png("2b-selection.png")
  redraw_ok.call("selection highlight")
  ui.type("X")
  check.call("drag selection is replaced by typing", ui.value("name") == "X")
  ui.press_key('a'.ord, ctrl)
  ui.press_key(SvgUi::KEY_BACKSPACE)
  check.call("Ctrl+A + Backspace clears", ui.value("name") == "")
  ui.type("A long name that is wider than the input box")
  ui.render_png("2c-long-text.png")
  redraw_ok.call("long text scrolls")
  ui.press_key(SvgUi::KEY_HOME, shift)
  ui.press_key(SvgUi::KEY_BACKSPACE)
  check.call("Shift+Home selects to the start", ui.value("name") == "")

  ui.press_key(SvgUi::KEY_ESCAPE)
  check.call("Escape leaves the input", !ui.typing?)

  ui.click("people-col0")
  names = ui.rows("people").map(&.first)
  check.call("header click sorts by column", names == names.sort_by(&.downcase))
  ui.scroll("people", 10) # wheel up: to the top
  check.call("wheel up reaches the first row", first_name.call == names.first)
  ui.scroll("people", -2) # wheel down two rows
  check.call("wheel down scrolls the table", first_name.call == names[2])
  redraw_ok.call("table sorted + scrolled")
  ui.click("people-row1")
  picked = ui.selected_index("people")
  ui.press_key(SvgUi::KEY_DOWN)
  check.call("row click + Down key move selection", !picked.nil? && ui.selected_index("people") == picked.not_nil! + 1)
  count = ui.rows("people").size
  ui.press_key(SvgUi::KEY_DELETE)
  check.call("Delete key removes the selected row", ui.rows("people").size == count - 1)

  ui.mouse_down(300, 20, 3)
  check.call("mouse events reported (right button)", ui.node("events").content.includes?("button 3"))
  ui.press_key('q'.ord, LibSDL::KMOD_CTRL)
  check.call("key events reported (Ctrl+Q)", ui.node("events").content == "key up Ctrl+Q")

  ui.select_index("people", 3)
  ui.mouse_move(*{300, 375})
  ui.render_png("3-final.png")
  redraw_ok.call("after all interactions")

  # Scaled windows: click at real window pixels computed by hand (Newsletter box is at 230,190 in SVG units).
  ui.resize(1920, 1830) # 3x
  ui.click_at(230 * 3, 190 * 3)
  check.call("hit-testing at 3x scale", !ui.checked?("newsletter"))
  ui.render_png("4-scaled-3x.png")
  redraw_ok.call("3x")
  ui.resize(1920, 610) # too wide: 1x, centred with 640 px bars left and right
  ui.click_at(230 + 640, 190)
  check.call("hit-testing in a letterboxed window", ui.checked?("newsletter"))
  ui.resize(640, 610)
  puts "display scale: #{SvgUi.display_scale} (Xft.dpi #{SvgUi.xft_dpi.inspect})"

  elapsed = Time.measure { 50.times { |i| ui.mouse_move(40 + i * 11, 100 + i * 9) } }
  puts "mouse move incl. re-render: #{(elapsed / 50).total_milliseconds.round(1)} ms"
  puts failures == 0 ? "all passed" : "#{failures} failed"
  exit(failures == 0 ? 0 : 1)
end

ui.run("SVG UI demo (scale #{scale || SvgUi.display_scale})", scale)
