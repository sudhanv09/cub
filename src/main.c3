module cub;
import std;
import std::core::dstring;

const int WIDTH     = 900;
const int HEIGHT    = 600;
const int PAD_X     = 24;
const int PAD_Y     = 24;
const float FONT_PX = 20.0f;

const char[4] BG_COLOR     = { 30, 30, 36, 255 };
const char[3] FG_COLOR     = { 240, 240, 245 };
const char[3] CURSOR_COLOR = { 235, 190, 100 };
const char[3] SEL_COLOR    = { 62, 74, 102 };
const char[3] BAR_BG_COLOR = { 42, 42, 52 };
const char[3] BAR_MISS_RGB = { 230, 120, 120 };

fn sz keep_point_visible(Buffer* buf, sz scroll_line, sz visible_lines)
{
  if (visible_lines == 0) return scroll_line;
  LineCol lc = buf.text.byte_to_line_col(buf.point);
  if (lc.line < scroll_line) return lc.line;
  if (lc.line >= scroll_line + visible_lines) return lc.line - visible_lines + 1;
  return scroll_line;
}

fn int keep_x_visible(int point_x, int scroll_x, int usable_w)
{
  if (usable_w <= 0) return scroll_x;
  int margin = 24;
  if (point_x < scroll_x) return point_x;
  if (point_x >= scroll_x + usable_w - margin) return point_x - usable_w + margin;
  return scroll_x;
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
  int scroll_x    = 0;
  bool follow_pt  = true;
  int line_height = renderer.line_height(FONT_PX);
  char[] clipboard;
  defer if (clipboard.len > 0) free(clipboard);

  bool searching       = false;
  bool search_missed   = false;
  sz search_origin     = 0;
  DString search_query = dstring::new(mem);
  defer search_query.free();

  while (!win.should_close())
  {
    renderer.sync_size(win);

    int bar_h        = searching ? line_height + 10 : 0;
    int usable_h     = renderer.fb_h - PAD_Y * 2 - bar_h;
    int usable_w     = renderer.fb_w - PAD_X * 2;
    sz visible_lines = line_height > 0 && usable_h > 0 ? (sz)(usable_h / line_height) : 1;
    sz max_scroll    = buf.text.line_count() > 0 ? buf.text.line_count() - 1 : 0;
    if (scroll_line > max_scroll) scroll_line = max_scroll;
    if (follow_pt)
    {
      scroll_line = keep_point_visible(&buf, scroll_line, visible_lines);
      scroll_x = keep_x_visible(renderer.point_x_px(&buf, FONT_PX), scroll_x, usable_w);
    }

    renderer.clear(BG_COLOR);
    renderer.draw_buffer(&buf, scroll_line, scroll_x, PAD_X, PAD_Y, FONT_PX, FG_COLOR, CURSOR_COLOR, SEL_COLOR);

    if (searching)
    {
      int bar_y = renderer.fb_h - bar_h;
      renderer.draw_rect(0, bar_y, renderer.fb_w, bar_h, BAR_BG_COLOR);
      @pool()
      {
        String line = string::tformat("find: %s", search_query.str_view());
        char[3] col = search_missed ? BAR_MISS_RGB : FG_COLOR;
        renderer.draw_string(line, PAD_X, bar_y + 5, FONT_PX, col);
      };
    }

    win.blit_surface(renderer.surf);

    if (try e = gfx::wait(gfx::WAIT_FOREVER))
    {
      switch (e.type)
      {
        case WINDOW_CLOSE:
          return;
        case MOUSE_SCROLL:
          follow_pt = false;
          int dy = (int)(e.delta.vector.y * 3.0f);
          if (dy == 0 && e.delta.vector.y != 0.0f) dy = e.delta.vector.y > 0.0f ? 1 : -1;
          if (dy > 0)
          {
            scroll_line = scroll_line > (sz)dy ? scroll_line - (sz)dy : 0;
          }
          else if (dy < 0)
          {
            scroll_line += (sz)(-dy);
            if (scroll_line > max_scroll) scroll_line = max_scroll;
          }
          int dx = (int)(e.delta.vector.x * 24.0f);
          scroll_x += dx;
          if (scroll_x < 0) scroll_x = 0;
        case KEY_CHAR:
          if (e.key_char.value >= 32 && e.key_char.value != 127)
          {
            follow_pt = true;
            if (searching)
            {
              search_query.append_char((char)e.key_char.value);
              search_missed = !buf.find_next(search_query.str_view(), search_origin);
            }
            else
            {
              buf.insert_char((char)e.key_char.value);
            }
          }
        case KEY_PRESSED:
          follow_pt = true;
          if (e.key.mod.control)
          {
            if (e.key.value == HOME)
            {
              buf.move_buffer_start(e.key.mod.shift);
            }
            else if (e.key.value == END)
            {
              buf.move_buffer_end(e.key.mod.shift);
            }
            else if (e.key.value == S)
            {
              if (catch err = buf.save())
              {
                io::eprintfn("cub: failed to save '%s': %s", buf.path, err);
              }
            }
            else if (e.key.value == F)
            {
              if (!searching)
              {
                searching = true;
                search_origin = buf.point;
                search_missed = false;
              }
              else if (search_query.len() > 0)
              {
                search_origin = buf.point;
                search_missed = !buf.find_next(search_query.str_view(), buf.point);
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
              searching = false;
              buf.clear_selection();
            }
            break;
          }
          if (searching)
          {
            switch (e.key.value)
            {
              case ESCAPE:
                searching = false;
              case ENTER:
                if (search_query.len() > 0)
                {
                  search_missed = !buf.find_next(search_query.str_view(), buf.point);
                  search_origin = buf.selection_range().active ? buf.selection_range().start : buf.point;
                }
              case BACK_SPACE:
                if (search_query.len() > 0)
                {
                  search_query.delete(search_query.len() - 1, 1);
                  search_missed = search_query.len() > 0 && !buf.find_next(search_query.str_view(), search_origin);
                }
              default:
                break;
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