module cub;
import std;

const int WIDTH     = 900;
const int HEIGHT    = 600;
const float FONT_PX = 28.0f;

const char[4] BG_COLOR = { 30, 30, 36, 255 };
const char[3] FG_COLOR = { 240, 240, 245 };

fn void main(String[] args)
{
  Buffer buf;
  defer buf.free();

  if (args.len > 1)
  {
    if (catch err = buf.load_file(args[1]))
    {
      io::eprintfn("cub: failed to load '%s': %s", args[1], err);
      return;
    }
  }

  gfx::init("cub")!!;
  defer gfx::finalize();

  GfxWindow* win = gfx::create_window("cub", 200, 200, WIDTH, HEIGHT)!!;
  defer win.destroy();

  Renderer renderer = init_renderer(win, "/home/sudhanv/.local/share/fonts/sfmono/LigaSFMonoNerdFont-Regular.otf", WIDTH, HEIGHT)!!;
  defer renderer.free();

  while (!win.should_close())
  {
    renderer.sync_size(win);
    renderer.clear(BG_COLOR);
    renderer.draw_text(&buf.text, 30, 30, FONT_PX, FG_COLOR);
    win.blit_surface(renderer.surf);

    if (try e = gfx::wait(gfx::WAIT_FOREVER))
    {
      switch (e.type)
      {
        case WINDOW_CLOSE:
          return;
        case KEY_CHAR:
          if (e.key_char.value >= 32 && e.key_char.value != 127)
          {
            buf.append_char((char)e.key_char.value);
          }
        case KEY_PRESSED:
          if (e.key.value == ESCAPE) return;
          if (e.key.value == ENTER) buf.append_char('\n');
          if (e.key.value == BACK_SPACE) buf.backspace();
        default:
          break;
      }
    }
  }
}