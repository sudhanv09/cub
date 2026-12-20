module cub;
import std;
import std::core::dstring;

const int WIDTH  = 900;
const int HEIGHT = 600;

struct Editor
{
  Buffer buf;
  sz scroll_line;
  int scroll_x;
  bool follow_pt;
  bool should_quit;
  bool confirm_quit;
  bool ctrl_left_down;
  bool ctrl_right_down;

  char[] clipboard;
  bool use_system_clipboard;

  bool searching;
  bool search_missed;
  sz search_origin;
  DString search_query;

  bool saving_as;
  DString save_path;

  DString echo_msg;
  bool echo_is_error;
}

fn void Editor.init(&self, bool use_system_clipboard = true)
{
  *self = {
    .follow_pt = true,
    .use_system_clipboard = use_system_clipboard,
    .search_query = dstring::new(mem),
    .save_path = dstring::new(mem),
    .echo_msg = dstring::new(mem),
  };
}

fn void Editor.free(&self)
{
  self.buf.free();
  if (self.clipboard.len > 0) free(self.clipboard);
  self.search_query.free();
  self.save_path.free();
  self.echo_msg.free();
  *self = {};
}

fn void Editor.set_echo(&self, String text, bool err = false)
{
  self.echo_msg.clear();
  self.echo_msg.append(text);
  self.echo_is_error = err;
}

fn sz encode_utf8(uint cp, char[4]* out)
{
  if (cp < 0x80)
  {
    (*out)[0] = (char)cp;
    return 1;
  }
  if (cp < 0x800)
  {
    (*out)[0] = (char)(0xC0 | (cp >> 6));
    (*out)[1] = (char)(0x80 | (cp & 0x3F));
    return 2;
  }
  if (cp >= 0xD800 && cp <= 0xDFFF) return 0;
  if (cp < 0x10000)
  {
    (*out)[0] = (char)(0xE0 | (cp >> 12));
    (*out)[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
    (*out)[2] = (char)(0x80 | (cp & 0x3F));
    return 3;
  }
  if (cp <= 0x10FFFF)
  {
    (*out)[0] = (char)(0xF0 | (cp >> 18));
    (*out)[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    (*out)[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    (*out)[3] = (char)(0x80 | (cp & 0x3F));
    return 4;
  }
  return 0;
}

fn sz Editor.max_scroll(&self)
{
  sz lines = self.buf.text.line_count();
  return lines > 0 ? lines - 1 : 0;
}

fn bool Editor.request_quit(&self)
{
  if (!self.buf.dirty || self.confirm_quit)
  {
    self.should_quit = true;
    return false;
  }
  self.confirm_quit = true;
  self.set_echo("Unsaved changes! Press Ctrl+Q again to quit (any other key cancels)", true);
  return true;
}

fn bool Editor.handle_event(&self, GfxEvent* e, sz visible_lines)
{
  sz max_scroll = self.max_scroll();

  switch (e.type)
  {
    case WINDOW_CLOSE:
      return self.request_quit();
    case WINDOW_RESIZED:
    case WINDOW_MAXIMIZED:
    case WINDOW_RESTORED:
    case WINDOW_FOCUS_IN:
    case WINDOW_FOCUS_OUT:
      self.ctrl_left_down = false;
      self.ctrl_right_down = false;
      return true;
    case KEY_RELEASED:
      if (e.key.value == CONTROL_L) self.ctrl_left_down = false;
      if (e.key.value == CONTROL_R) self.ctrl_right_down = false;
      return false;
    case MOUSE_MOTION:
    case MOUSE_RAW_MOTION:
    case MOUSE_ENTER:
    case MOUSE_LEAVE:
      return false;
    case MOUSE_SCROLL:
      self.follow_pt = false;
      int dy = (int)(e.delta.vector.y * 3.0f);
      if (dy == 0 && e.delta.vector.y != 0.0f) dy = e.delta.vector.y > 0.0f ? 1 : -1;
      if (dy > 0)
      {
        self.scroll_line = self.scroll_line > (sz)dy ? self.scroll_line - (sz)dy : 0;
      }
      else if (dy < 0)
      {
        self.scroll_line += (sz)(-dy);
        if (self.scroll_line > max_scroll) self.scroll_line = max_scroll;
      }
      int dx = (int)(e.delta.vector.x * 24.0f);
      self.scroll_x += dx;
      if (self.scroll_x < 0) self.scroll_x = 0;
      return true;
    case KEY_CHAR:
      if (self.ctrl_left_down || self.ctrl_right_down) return false;
      if (e.key_char.value >= 32 && e.key_char.value != 127)
      {
        char[4] utf8;
        sz n = encode_utf8(e.key_char.value, &utf8);
        if (n == 0) return false;

        self.confirm_quit = false;
        self.follow_pt = true;
        if (self.saving_as)
        {
          self.save_path.append((String)utf8[:n]);
        }
        else if (self.searching)
        {
          self.search_query.append((String)utf8[:n]);
          self.search_missed = !self.buf.find_next(self.search_query.str_view(), self.search_origin);
        }
        else
        {
          self.set_echo("");
          self.buf.insert_bytes(utf8[:n]);
        }
        return true;
      }
      return false;
    case KEY_PRESSED:
      if (e.key.value == CONTROL_L)
      {
        self.ctrl_left_down = true;
        return false;
      }
      if (e.key.value == CONTROL_R)
      {
        self.ctrl_right_down = true;
        return false;
      }
      bool is_mod_key = e.key.value == SHIFT_L || e.key.value == SHIFT_R || e.key.value == ALT_L || e.key.value == ALT_R || e.key.value == SUPER_L
        || e.key.value == SUPER_R;
      if (is_mod_key) return false;

      if (e.key.mod.control && e.key.value == Q)
      {
        return self.request_quit();
      }
      bool had_confirm_quit = self.confirm_quit;
      self.confirm_quit = false;
      if (had_confirm_quit) self.set_echo("");

      self.follow_pt = true;
      if (e.key.mod.control)
      {
        if (e.key.value == HOME)
        {
          self.buf.move_buffer_start(e.key.mod.shift);
        }
        else if (e.key.value == END)
        {
          self.buf.move_buffer_end(e.key.mod.shift);
        }
        else if (e.key.value == S)
        {
          if (e.key.mod.shift || self.buf.path.len == 0)
          {
            self.searching = false;
            self.saving_as = true;
            self.save_path.clear();
            if (self.buf.path.len > 0) self.save_path.append(self.buf.path);
            self.set_echo("");
          }
          else
          {
            @pool()
            {
              if (catch err = self.buf.save())
              {
                self.set_echo(string::tformat("Save failed: %s", err), true);
              }
              else
              {
                self.set_echo(string::tformat("Saved %s", self.buf.path));
              }
            };
          }
        }
        else if (e.key.value == F)
        {
          self.saving_as = false;
          if (!self.searching)
          {
            self.searching = true;
            self.search_origin = self.buf.point;
            self.search_missed = false;
          }
          else if (self.search_query.len() > 0)
          {
            self.search_origin = self.buf.point;
            self.search_missed = !self.buf.find_next(self.search_query.str_view(), self.buf.point);
          }
        }
        else if (e.key.value == A)
        {
          self.buf.select_all();
        }
        else if (e.key.value == Z)
        {
          if (e.key.mod.shift)
          {
            self.set_echo(self.buf.redo() ? "Redo" : "Nothing to redo");
          }
          else
          {
            self.set_echo(self.buf.undo() ? "Undo" : "Nothing to undo");
          }
        }
        else if (e.key.value == Y)
        {
          self.set_echo(self.buf.redo() ? "Redo" : "Nothing to redo");
        }
        else if (e.key.value == C)
        {
          char[] copied = self.buf.copy_selection();
          if (copied.len > 0)
          {
            if (self.clipboard.len > 0) free(self.clipboard);
            self.clipboard = copied;
            if (self.use_system_clipboard)
            {
              GfxDataTransfer transfer = { .text = (String)self.clipboard, .type = TEXT };
              (void)gfx::write_clipboard(&transfer);
            }
            @pool()
            {
              self.set_echo(string::tformat("Copied %d bytes", copied.len));
            };
          }
        }
        else if (e.key.value == X)
        {
          char[] cut = self.buf.cut_selection();
          if (cut.len > 0)
          {
            if (self.clipboard.len > 0) free(self.clipboard);
            self.clipboard = cut;
            if (self.use_system_clipboard)
            {
              GfxDataTransfer transfer = { .text = (String)self.clipboard, .type = TEXT };
              (void)gfx::write_clipboard(&transfer);
            }
            @pool()
            {
              self.set_echo(string::tformat("Cut %d bytes", cut.len));
            };
          }
        }
        else if (e.key.value == V)
        {
          bool pasted = false;
          if (self.use_system_clipboard) @pool()
          {
            if (try data = gfx::read_clipboard(tmem, TEXT))
            {
              if (data.text.len > 0)
              {
                self.buf.paste_bytes((char[])data.text);
                pasted = true;
              }
            }
          };
          if (!pasted && self.clipboard.len > 0)
          {
            self.buf.paste_bytes(self.clipboard);
          }
        }
        else if (e.key.value == G)
        {
          self.searching = false;
          self.saving_as = false;
          self.buf.clear_selection();
          self.set_echo("");
        }
        else
        {
          return had_confirm_quit;
        }
        return true;
      }
      if (self.saving_as)
      {
        switch (e.key.value)
        {
          case ESCAPE:
            self.saving_as = false;
            self.set_echo("");
            return true;
          case ENTER:
            String target = self.save_path.str_view();
            if (target.len == 0)
            {
              self.saving_as = false;
              self.set_echo("Save cancelled");
              return true;
            }
            @pool()
            {
              if (catch err = self.buf.save_as(target))
              {
                self.set_echo(string::tformat("Save failed: %s", err), true);
              }
              else
              {
                self.saving_as = false;
                self.set_echo(string::tformat("Saved %s", self.buf.path));
              }
            };
            return true;
          case BACK_SPACE:
            if (self.save_path.len() > 0)
            {
              self.save_path.delete(self.save_path.len() - 1, 1);
            }
            return true;
          default:
            return false;
        }
      }
      if (self.searching)
      {
        switch (e.key.value)
        {
          case ESCAPE:
            self.searching = false;
            return true;
          case ENTER:
            if (self.search_query.len() > 0)
            {
              self.search_missed = !self.buf.find_next(self.search_query.str_view(), self.buf.point);
              self.search_origin = self.buf.selection_range().active ? self.buf.selection_range().start : self.buf.point;
            }
            return true;
          case BACK_SPACE:
            if (self.search_query.len() > 0)
            {
              self.search_query.delete(self.search_query.len() - 1, 1);
              self.search_missed = self.search_query.len() > 0 && !self.buf.find_next(self.search_query.str_view(), self.search_origin);
            }
            return true;
          default:
            return false;
        }
      }
      bool extend = e.key.mod.shift;
      switch (e.key.value)
      {
        case ESCAPE:
          self.buf.clear_selection();
          self.set_echo("");
          return true;
        case ENTER:
          self.set_echo("");
          self.buf.insert_char('\n');
          return true;
        case TAB:
          self.set_echo("");
          self.buf.insert_char('\t');
          return true;
        case BACK_SPACE:
          self.set_echo("");
          self.buf.backspace();
          return true;
        case DELETE:
          self.set_echo("");
          self.buf.delete_forward();
          return true;
        case LEFT:
          self.buf.move_left(extend);
          return true;
        case RIGHT:
          self.buf.move_right(extend);
          return true;
        case UP:
          self.buf.move_up(1, extend);
          return true;
        case DOWN:
          self.buf.move_down(1, extend);
          return true;
        case HOME:
          self.buf.move_line_start(extend);
          return true;
        case END:
          self.buf.move_line_end(extend);
          return true;
        case PAGE_UP:
          self.buf.move_up(visible_lines, extend);
          return true;
        case PAGE_DOWN:
          self.buf.move_down(visible_lines, extend);
          return true;
        default:
          return false;
      }
    default:
      return false;
  }
}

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
  Editor ed;
  ed.init();
  defer ed.free();

  if (args.len > 1)
  {
    if (catch err = ed.buf.load_file(args[1]))
    {
      io::eprintfn("cub: failed to load '%s': %s", args[1], err);
      return;
    }
  }

  UiConfig ui = default_ui_config();

  gfx::init("cub")!!;
  defer gfx::finalize();

  GfxWindow* win = gfx::create_window("cub", 200, 200, WIDTH, HEIGHT)!!;
  defer win.destroy();

  // Suppress high-frequency mouse events we don't use so they don't fill MAX_EVENTS.
  win.set_disabled_events({ .mouse_motion, .mouse_raw_motion, .mouse_enter, .mouse_leave });

  Renderer renderer = init_renderer(win, "/home/sudhanv/.local/share/fonts/sfmono/LigaSFMonoNerdFont-Regular.otf", WIDTH, HEIGHT)!!;
  defer renderer.free();

  bool needs_redraw = true;
  UiLayout layout   = {};

  while (!win.should_close() && !ed.should_quit)
  {
    GfxPoint cur = win.get_size();
    if (cur.x > 0 && cur.y > 0 && (cur.x != renderer.fb_w || cur.y != renderer.fb_h))
    {
      renderer.sync_size(win);
      needs_redraw = true;
    }

    if (needs_redraw)
    {
      int line_h = renderer.line_height(ui.font_px);
      int char_w = renderer.char_width(ui.font_px);
      layout = compute_ui_layout(&ui, renderer.fb_w, renderer.fb_h, line_h, char_w, ed.buf.text.line_count());

      sz max_scroll = ed.max_scroll();
      if (ed.scroll_line > max_scroll) ed.scroll_line = max_scroll;
      if (ed.follow_pt)
      {
        ed.scroll_line = keep_point_visible(&ed.buf, ed.scroll_line, layout.visible_lines);
        ed.scroll_x = keep_x_visible(renderer.point_x_px(&ed.buf, ui.font_px), ed.scroll_x, layout.usable_w);
      }

      renderer.clear(ui.bg);
      renderer.draw_buffer(&ed.buf, ed.scroll_line, ed.scroll_x, &ui, &layout);
      renderer.draw_mode_line(&ed.buf, &ui, &layout);

      if (ed.saving_as)
      {
        @pool()
        {
          String line = string::tformat("save as: %s", ed.save_path.str_view());
          renderer.draw_echo_line(line, ed.echo_is_error, &ui, &layout);
        };
      }
      else if (ed.searching)
      {
        @pool()
        {
          String line = string::tformat("find: %s", ed.search_query.str_view());
          renderer.draw_echo_line(line, ed.search_missed, &ui, &layout);
        };
      }
      else
      {
        renderer.draw_echo_line(ed.echo_msg.str_view(), ed.echo_is_error, &ui, &layout);
      }

      win.blit_surface(renderer.surf);
      needs_redraw = false;
    }

    if (try first = gfx::wait(gfx::WAIT_FOREVER))
    {
      // Drain every queued event before redrawing so fast typing never drops keys.
      GfxEvent ev = first;
      while (true)
      {
        if (ed.handle_event(&ev, layout.visible_lines))
        {
          needs_redraw = true;
        }
        if (!ed.should_quit && win.should_close())
        {
          win.set_should_close(false);
        }
        if (ed.should_quit) break;

        GfxEvent? next = gfx::poll();
        if (catch next) break;
        ev = next;
      }
    }
  }
}