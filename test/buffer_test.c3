module cub;
import std;
import std::core::dstring;

fn void test_buffer_load_file_and_dirty() @test
{
  Buffer buf;
  defer buf.free();

  assert(!buf.dirty);
  assert(buf.text.len() == 0);

  buf.load_file("project.json")!!;
  assert(buf.path == "project.json");
  assert(!buf.dirty);

  char[] expected = file::load(mem, "project.json")!!;
  defer free(expected);

  assert_buf_matches(&buf.text, (String)expected);

  buf.append_char('!');
  assert(buf.dirty);
  assert(buf.text.len() == expected.len + 1);

  buf.backspace();
  assert(buf.text.len() == expected.len);
  assert_buf_matches(&buf.text, (String)expected);
}

fn void test_buffer_load_missing_file_preserves_state() @test
{
  Buffer buf;
  defer buf.free();

  buf.append_char('x');
  assert(buf.dirty);

  if (catch buf.load_file("__does_not_exist__.txt"))
  {
    assert(buf.dirty);
    assert_buf_matches(&buf.text, "x");
    return;
  }
  assert(false, "expected loading missing file to fail");
}

fn void test_buffer_cursor_and_editing() @test
{
  Buffer buf;
  defer buf.free();

  String lines = "abcdef\nhi\n123456";
  buf.text.append(lines);
  buf.point = 4; // 'e' on line 0
  buf.sync_preferred_col();

  // Down crosses shorter line "hi" (len 2), then recovers col 4 on line 2.
  buf.move_down();
  assert(buf.point == 9); // end of "hi"
  buf.move_down();
  assert(buf.point == 14); // '5' (col 4 of "123456")

  // Up -> Home -> insert 'X' -> End -> delete_forward (at EOF, no-op)
  buf.move_up();
  buf.move_line_start();
  assert(buf.point == 7);
  buf.insert_char('X');
  assert_buf_matches(&buf.text, "abcdef\nXhi\n123456");
  assert(buf.point == 8);

  buf.move_line_end();
  assert(buf.point == 10);
  buf.delete_forward(); // deletes '\n'
  assert_buf_matches(&buf.text, "abcdef\nXhi123456");
  assert(buf.point == 10);

  buf.move_left();
  buf.backspace(); // deletes 'h'
  assert_buf_matches(&buf.text, "abcdef\nXi123456");
  assert(buf.point == 8);
}