module cub;
import std;

const int WIDTH     = 900;
const int HEIGHT    = 600;
const int PAD_X     = 24;
const int PAD_Y     = 24;
const float FONT_PX = 20.0f;

const char[4] BG_COLOR     = { 30, 30, 36, 255 };
const char[3] FG_COLOR     = { 240, 240, 245 };
const char[3] CURSOR_COLOR = { 235, 190, 100 };
const char[3] SEL_COLOR    = { 62, 74, 102 };

fn sz keep_point_visible(Buffer* buf, sz scroll_line, sz visible_lines)
{
  if (visible_lines == 0) return scroll_line;
  LineCol lc = buf.text.byte_to_line_col(buf.point);
  if (lc.line < scroll_line) return lc.line;
  if (lc.line >= scroll_line + visible_lines) return lc.line - visible_lines + 1;
  return scroll_line;
}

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

  sz scroll_line  = 0;
  int line_height = renderer.line_height(FONT_PX);
  char[] clipboard;
  defer if (clipboard.len > 0) free(clipboard);

  while (!win.should_close())
  {
    renderer.sync_size(win);

    int usable_h     = renderer.fb_h - PAD_Y * 2;
    sz visible_lines = line_height > 0 && usable_h > 0 ? (sz)(usable_h / line_height) : 1;
    scroll_line = keep_point_visible(&buf, scroll_line, visible_lines);

    renderer.clear(BG_COLOR);
    renderer.draw_buffer(&buf, scroll_line, PAD_X, PAD_Y, FONT_PX, FG_COLOR, CURSOR_COLOR, SEL_COLOR);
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
            buf.insert_char((char)e.key_char.value);
          }
        case KEY_PRESSED:
          if (e.key.mod.control)
          {
            if (e.key.value == S)
            {
              if (catch err = buf.save())
              {
                io::eprintfn("cub: failed to save '%s': %s", buf.path, err);
              }
            }
            else if (e.key.value == A)
            {
              buf.select_all();
            }
            else if (e.key.value == C)
            {
              char[] copied = buf.copy_selection();
              if (copied.len > 0)
              {
                if (clipboard.len > 0) free(clipboard);
                clipboard = copied;
                GfxDataTransfer transfer = { .text = (String)clipboard, .type = TEXT };
                (void)gfx::write_clipboard(&transfer);
              }
            }
            else if (e.key.value == X)
            {
              char[] cut = buf.cut_selection();
              if (cut.len > 0)
              {
                if (clipboard.len > 0) free(clipboard);
                clipboard = cut;
                GfxDataTransfer transfer = { .text = (String)clipboard, .type = TEXT };
                (void)gfx::write_clipboard(&transfer);
              }
            }
            else if (e.key.value == V)
            {
              bool pasted = false;
              @pool()
              {
                if (try data = gfx::read_clipboard(tmem, TEXT))
                {
                  if (data.text.len > 0)
                  {
                    buf.paste_bytes((char[])data.text);
                    pasted = true;
                  }
                }
              };
              if (!pasted && clipboard.len > 0)
              {
                buf.paste_bytes(clipboard);
              }
            }
            else if (e.key.value == G)
            {
              buf.clear_selection();
            }
            break;
          }
          bool extend = e.key.mod.shift;
          switch (e.key.value)
          {
            case ESCAPE:
              return;
            case ENTER:
              buf.insert_char('\n');
            case TAB:
              buf.insert_char('\t');
            case BACK_SPACE:
              buf.backspace();
            case DELETE:
              buf.delete_forward();
            case LEFT:
              buf.move_left(extend);
            case RIGHT:
              buf.move_right(extend);
            case UP:
              buf.move_up(1, extend);
            case DOWN:
              buf.move_down(1, extend);
            case HOME:
              buf.move_line_start(extend);
            case END:
              buf.move_line_end(extend);
            case PAGE_UP:
              buf.move_up(visible_lines, extend);
            case PAGE_DOWN:
              buf.move_down(visible_lines, extend);
            default:
              break;
          }
        default:
          break;
      }
    }
  }
}