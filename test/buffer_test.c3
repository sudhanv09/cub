module cub;
import std;
import std::core::dstring;
import std::os::posix;
import std::io::path;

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

fn void test_buffer_save_roundtrip() @test
{
  String tmp_path = "build/__cub_save_test__.txt";

  Buffer writer;
  defer writer.free();
  writer.path = tmp_path.copy(mem);

  String initial = "line one\nline two that crosses leaf bounds\nline three\n";
  writer.text.append(initial);
  writer.dirty = true;
  writer.save()!!;
  assert(!writer.dirty);
  defer (void)file::delete(tmp_path);

  Buffer reader;
  defer reader.free();
  reader.load_file(tmp_path)!!;
  assert(!reader.dirty);
  assert_buf_matches(&reader.text, initial);

  // Saving an untitled buffer fails cleanly.
  Buffer untitled;
  defer untitled.free();
  if (catch untitled.save()) return;
  assert(false, "expected saving untitled buffer to fail");
}

fn void test_buffer_selection() @test
{
  Buffer buf;
  defer buf.free();
  buf.text.append("hello world");
  buf.point = 6;

  // Extend right
  buf.move_right(true);
  buf.move_right(true);
  Selection sel = buf.selection_range();
  assert(sel.active && sel.start == 6 && sel.end == 8);

  // Typing replaces the active selection ("wo" -> "W")
  buf.insert_char('W');
  assert_buf_matches(&buf.text, "hello Wrld");
  assert(!buf.selection_range().active);
  assert(buf.point == 7);

  // Backward selection (mark > point)
  buf.move_line_start(true);
  sel = buf.selection_range();
  assert(sel.active && sel.start == 0 && sel.end == 7);

  // Backspace deletes selection
  buf.backspace();
  assert_buf_matches(&buf.text, "rld");
  assert(buf.point == 0);
  assert(!buf.selection_range().active);

  // Select all and clear on unshifted move
  buf.select_all();
  assert(buf.selection_range().start == 0 && buf.selection_range().end == 3);
  buf.move_left(false);
  assert(!buf.selection_range().active);
}

fn void test_buffer_copy_cut_paste() @test
{
  Buffer buf;
  defer buf.free();
  buf.text.append("alpha beta gamma delta epsilon");

  // Select across leaf boundaries and copy
  buf.point = 6;
  for (int i = 0; i < 18; i++) buf.move_right(true);
  char[] copied = buf.copy_selection();
  defer free(copied);
  assert((String)copied == "beta gamma delta e");
  assert_buf_matches(&buf.text, "alpha beta gamma delta epsilon");

  // Cut removes selection
  char[] cut = buf.cut_selection();
  defer free(cut);
  assert((String)cut == "beta gamma delta e");
  assert_buf_matches(&buf.text, "alpha psilon");
  assert(buf.point == 6);

  // Paste replaces selection
  buf.move_line_end(true);
  buf.paste_bytes(cut);
  assert_buf_matches(&buf.text, "alpha beta gamma delta e");
  assert(buf.point == 6 + cut.len);
}

fn void test_buffer_save_as_and_failure() @test
{
  String path1 = "build/__cub_save_as_1__.txt";
  String path2 = "build/__cub_save_as_2__.txt";
  defer (void)file::delete(path1);
  defer (void)file::delete(path2);

  Buffer buf;
  defer buf.free();
  buf.text.append("hello save as");
  buf.dirty = true;

  // Save As from untitled sets path and clears dirty.
  buf.save_as(path1)!!;
  assert(buf.path == path1);
  assert(!buf.dirty);

  // Failed Save As leaves existing path and dirty state untouched.
  buf.insert_char('!');
  assert(buf.dirty);
  if (catch buf.save_as("build/__missing_dir__/out.txt"))
  {
    assert(buf.path == path1);
    assert(buf.dirty);
  }
  else
  {
    assert(false, "expected save_as into missing dir to fail");
  }

  // Save As to a new valid path switches path and writes updated content.
  buf.save_as(path2)!!;
  assert(buf.path == path2);
  assert(!buf.dirty);

  Buffer check;
  defer check.free();
  check.load_file(path2)!!;
  assert_buf_matches(&check.text, "!hello save as");
}

fn void test_atomic_save_preserves_mode_and_symlink() @test => @pool()
{
  String target = "build/__cub_atomic_target__.sh";
  String link   = "build/__cub_atomic_link__.sh";
  defer (void)file::delete(link);
  defer (void)file::delete(target);

  Buffer initial;
  defer initial.free();
  initial.text.append("#!/bin/sh\necho old\n");
  initial.save_as(target)!!;
  assert(posix::chmod(target.zstr_tcopy(), 0o755) == 0);
  assert(posix::symlink("__cub_atomic_target__.sh", link.zstr_tcopy()) == 0);

  // Save through the symlink.
  Buffer buf;
  defer buf.free();
  buf.load_file(link)!!;
  buf.select_all();
  buf.paste_bytes("#!/bin/sh\necho new\n");
  buf.save()!!;
  assert(!buf.dirty);

  // Symlink must still be a symlink, and executable bits must survive.
  assert(path::is_link(path::tnew(link)!!));
  assert(cub_get_file_mode(target.zstr_tcopy()) == 0o755);

  Buffer verify;
  defer verify.free();
  verify.load_file(target)!!;
  assert_buf_matches(&verify.text, "#!/bin/sh\necho new\n");
}

fn void test_buffer_undo_redo_grouping_and_dirty() @test
{
  String tmp_path = "build/__cub_undo_test__.txt";
  defer (void)file::delete(tmp_path);

  Buffer buf;
  defer buf.free();
  buf.path = tmp_path.copy(mem);

  String typed = "hello world";
  for (sz i = 0; i < typed.len; i++) buf.insert_char(typed[i]);
  assert_buf_matches(&buf.text, "hello world");
  assert(buf.dirty);

  // Save at "hello world".
  buf.save()!!;
  assert(!buf.dirty);

  // Undo groups words and whitespace cleanly.
  assert(buf.undo());
  assert_buf_matches(&buf.text, "hello ");
  assert(buf.dirty);

  assert(buf.undo());
  assert_buf_matches(&buf.text, "hello");

  assert(buf.undo());
  assert_buf_matches(&buf.text, "");
  assert(!buf.undo());

  // Redo restores all three groups and clears dirty at the saved point.
  assert(buf.redo());
  assert_buf_matches(&buf.text, "hello");
  assert(buf.redo());
  assert_buf_matches(&buf.text, "hello ");
  assert(buf.redo());
  assert_buf_matches(&buf.text, "hello world");
  assert(!buf.dirty);
  assert(!buf.redo());

  // Replacing a selection undoes in one step and branches off redo.
  buf.undo(); // "hello "
  buf.insert_bytes("cub");
  assert(!buf.redo());
  assert_buf_matches(&buf.text, "hello cub");

  buf.move_left(true);
  buf.move_left(true);
  buf.insert_char('X');
  assert_buf_matches(&buf.text, "hello cX");

  assert(buf.undo());
  assert_buf_matches(&buf.text, "hello cub");
  assert(buf.point == 7);
}