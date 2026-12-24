-- A new empty .md file: type a heading into it, then TAB and M-RET must work.
-- The document model starts from an empty document here, as in every new note.
jit.off()
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local view = require "view"
local prompt = require "prompt"
local fold = require "fold"

local dir = "build/test_markdown_empty_file_tmp"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)
local path = dir .. "/new.md"
os.remove(path)

H.keys("C-x C-f")
local mb = require("minibuffer").active()
mb.state.text = path
H.keys("M-enter")
H.eq(H.buf().name, "new.md", "new file buffer")
H.eq(H.buf().major_mode, "markdown-mode", "new .md file gets markdown-mode")
H.eq(H.text(), "", "new file is empty")

H.type("# Heading")
H.keys("enter")
H.type("body")
H.eq(H.text(), "# Heading\nbody", "typed heading and body")
view.current():set_point(0)
H.keys("tab")
H.eq(#fold.ranges(view.current()), 1, "TAB folds the heading typed into a new file")
H.keys("tab")
view.current():set_point(0)
H.keys("M-enter")
H.eq(H.text(), "# Heading\n# \nbody", "M-RET inserts a new heading")
print("markdown empty new file: ok")
