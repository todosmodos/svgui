require "./svg_ui"

# The whole UI lives in ui.svg (embedded at compile time); this file only wires behaviour to ids.
ui = SvgUi.new({{ read_file("#{__DIR__}/ui.svg") }})

count = 0
ui.on_click("inc") { count += 1; ui.set_text("count", count.to_s) }
ui.on_click("dec") { count -= 1; ui.set_text("count", count.to_s) }
ui.on_click("quit") { ui.quit }

if ARGV.first? == "--selftest"
  # Headless check: render, click +1 twice and -1 once, render again.
  ui.render_png("before.png", 420, 280)
  clicks = [{210, 180}, {210, 180}, {90, 180}, {10, 10}].map { |(x, y)| ui.click(x, y) }
  ui.render_png("after.png", 420, 280)
  puts "clicked: #{clicks.inspect}, count: #{count}"
  exit(clicks == ["inc", "inc", "dec", nil] && count == 1 ? 0 : 1)
end

ui.run("SVG UI demo", 420, 280)
