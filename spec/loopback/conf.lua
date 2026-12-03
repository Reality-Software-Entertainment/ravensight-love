-- Headless: no window, graphics or audio. Run from the repo root:
--   love spec/loopback
function love.conf(t)
  t.window = nil
  t.modules.window, t.modules.graphics, t.modules.audio, t.modules.sound = false, false, false, false
end
