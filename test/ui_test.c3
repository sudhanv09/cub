module cub;
import std;

fn void test_ui_layout_defaults() @test
{
  UiConfig cfg    = default_ui_config();
  UiLayout layout = compute_ui_layout(&cfg, 900, 600, 24, 12, 120);

  assert(layout.gutter_digits == 3);
  assert(layout.gutter_w == 5 * 12);
  assert(layout.scrollbar_w == 4);
  assert(layout.text_x == layout.gutter_w + cfg.pad_x);
  assert(layout.mode_y == layout.viewport_h);
  assert(layout.echo_y == layout.mode_y + layout.mode_h);
  assert(layout.echo_y + layout.echo_h == 600);
  assert(layout.visible_lines > 0);
}

fn void test_ui_layout_minimal_disabled_options() @test
{
  UiConfig cfg = default_ui_config();
  cfg.line_numbers = NONE;
  cfg.show_scrollbar = false;

  UiLayout layout = compute_ui_layout(&cfg, 800, 500, 20, 10, 5);
  assert(layout.gutter_w == 0);
  assert(layout.scrollbar_w == 0);
  assert(layout.text_x == cfg.pad_x);
  assert(layout.text_max_x == 800);
}
fn void test_ui_config_defaults_for_tabs_and_matches() @test
{
  UiConfig cfg = default_ui_config();
  assert(cfg.tab_width == 2);
  assert(cfg.match_bg != cfg.selection);
  assert(cfg.match_bg != (char[3]){ cfg.bg[0], cfg.bg[1], cfg.bg[2] });
}
