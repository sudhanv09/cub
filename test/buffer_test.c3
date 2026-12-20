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