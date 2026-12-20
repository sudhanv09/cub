module cub;
import std;

// Pixels ABI (owner: UI slice). Stubs so other slices compile; replaced by the
// real implementation. Internal entry points used by the runtime loop:
//   fn void? ui_open(GfxWindow* win)   create renderer state for the window
//   fn void ui_open_headless()         fixed metrics, no window (batch/tests)
//   fn void ui_close()
//   fn bool ui_wants_redraw()          true after cub_ui_redraw or ui_mark_resized
//   fn void ui_draw(GfxWindow* win)    sync size, render, blit, clear the flag
//   fn void ui_mark_resized()

fn void? ui_open(GfxWindow* win)
{
}

fn void ui_open_headless()
{
}

fn void ui_close()
{
}

fn bool ui_wants_redraw() => false;

fn void ui_draw(GfxWindow* win)
{
}

fn void ui_mark_resized()
{
}

fn int cub_ui_set_echo(char* text, long len, int is_error) @export("cub_ui_set_echo")
{
  return CUB_OK;
}
