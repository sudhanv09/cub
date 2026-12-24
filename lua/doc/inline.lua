-- doc.inline: helpers shared by the Org and Markdown inline parsers.
--
--   split_lines(text) -> lines, byte_starts
--       each line is { start, finish, text }; start/finish are 0-based byte
--       offsets, finish includes the line ending, text has no "\n" or "\r\n".
--   trim_url(text, s, e) -> finish     end of a plain URL at s, punctuation dropped
--   timestamp(text, pos) -> fields, finish | nil
--       Org timestamp at pos, including ranges, repeaters and warnings.
--   entity(name) -> true | nil          known Org entity name
--   looks_like_image(target) -> bool
local M = {}

function M.split_lines(text, tick)
  local lines, starts = {}, {}
  local n = #text
  local pos = 1
  local i = 0
  while pos <= n do
    i = i + 1
    if tick and i % 256 == 0 then tick() end
    local nl = string.find(text, "\n", pos, true)
    local finish = nl or n
    local eol
    if nl then
      eol = nl - 1
      if eol >= pos - 1 and string.byte(text, nl - 1) == 13 then eol = eol - 1 end
    else
      eol = n
    end
    starts[i] = pos - 1
    lines[i] = { start = pos - 1, finish = finish, eol = eol, text = string.sub(text, pos, eol) }
    pos = finish + 1
  end
  starts[#lines + 1] = n
  return lines, starts
end

-- Characters that end a plain URL rather than belong to it.
local URL_TRAIL = { [","] = true, ["."] = true, [";"] = true, [":"] = true, ["!"] = true, ["?"] = true, ["'"] = true, ['"'] = true }

function M.trim_url(text, s, e)
  -- e is an exclusive 0-based offset; returns the trimmed exclusive end.
  local function ch(off) return string.sub(text, off + 1, off + 1) end
  while e > s do
    local c = ch(e - 1)
    if URL_TRAIL[c] then
      e = e - 1
    elseif c == ")" then
      local open, close = 0, 0
      for i = s, e - 1 do
        local x = ch(i)
        if x == "(" then open = open + 1 elseif x == ")" then close = close + 1 end
      end
      if close > open then e = e - 1 else break end
    elseif c == "]" then
      local open, close = 0, 0
      for i = s, e - 1 do
        local x = ch(i)
        if x == "[" then open = open + 1 elseif x == "]" then close = close + 1 end
      end
      if close > open then e = e - 1 else break end
    else
      break
    end
  end
  return e
end

local function parse_time(rest)
  local h, m, after = string.match(rest, "^(%d%d?):(%d%d)(.*)$")
  if not h then return nil, rest end
  local t = { hour = tonumber(h), minute = tonumber(m) }
  local eh, em, tail = string.match(after, "^%s*%-+%s*(%d%d?):(%d%d)(.*)$")
  if eh then
    t.end_hour, t.end_minute = tonumber(eh), tonumber(em)
    after = tail
  end
  return t, after
end

local function parse_one_timestamp(text, pos)
  local open = string.sub(text, pos, pos)
  if open ~= "<" and open ~= "[" then return nil end
  local close = open == "<" and ">" or "]"
  local stop = string.find(text, close, pos + 1, true)
  if not stop then return nil end
  local body = string.sub(text, pos + 1, stop - 1)
  local y, mo, d, rest = string.match(body, "^(%d%d%d%d)%-(%d%d)%-(%d%d)(.*)$")
  if not y then return nil end
  local t = {
    active = open == "<",
    year = tonumber(y), month = tonumber(mo), day = tonumber(d),
  }
  rest = rest:match("^%s+(.*)$") or rest
  -- day name: letters or "." (e.g. Mon, 周一, .)
  local day, r2 = rest:match("^([%a%.]+)%s+(.*)$")
  if day and not day:match("^%d") then
    t.dayname, rest = day, r2
  else
    local day2, r3 = rest:match("^([%a%.]+)%s*$")
    if day2 and not day2:match("^%d") then t.dayname, rest = day2, "" end
  end
  rest = rest:match("^%s*(.*)$")
  if rest ~= "" and rest:match("^%d%d?:%d%d") then
    local time, tail = parse_time(rest)
    if time then
      for k, v in pairs(time) do t[k] = v end
      rest = (tail or ""):match("^%s*(.*)$")
    end
  end
  -- repeaters and warnings, in any order
  while rest ~= "" do
    local kind, n, unit, tail = rest:match("^(%+%+?)%s*(%d+)%s*([hdwmy])(.*)$")
    if not kind then kind, n, unit, tail = rest:match("^(%.%+)%s*(%d+)%s*([hdwmy])(.*)$") end
    if kind then
      t.repeat_kind, t.repeat_n, t.repeat_unit = kind, tonumber(n), unit
      rest = tail:match("^%s*(.*)$")
    else
      local wn, wu, wt = rest:match("^%-%s*(%d+)%s*([hdwmy])(.*)$")
      if wn then
        t.warn_n, t.warn_unit = tonumber(wn), wu
        rest = wt:match("^%s*(.*)$")
      else
        break
      end
    end
  end
  return t, stop + 1
end

function M.timestamp(text, pos)
  local t, finish = parse_one_timestamp(text, pos)
  if not t then return nil end
  -- a date range is <one>--<two>
  if string.sub(text, finish, finish + 1) == "--" then
    local t2, finish2 = parse_one_timestamp(text, finish + 2)
    if t2 then
      t.end_ts = t2
      t.range = true
      finish = finish2
    end
  end
  return t, finish
end

function M.looks_like_image(target)
  local path = target:gsub("^file:", ""):gsub("::.*$", ""):gsub("[?#].*$", "")
  local ext = path:lower():match("%.([a-z0-9]+)$")
  return ext == "png" or ext == "jpg" or ext == "jpeg" or ext == "gif" or ext == "svg"
      or ext == "webp" or ext == "bmp" or ext == "tif" or ext == "tiff" or ext == "xpm" or ext == "avif"
end

local ENTITY_NAMES = [[Agrave agrave Aacute aacute Acirc acirc Amacr amacr Atilde atilde Auml auml Aring AA aring AElig aelig Ccedil ccedil Egrave egrave Eacute eacute Ecirc ecirc Euml euml Igrave igrave Iacute iacute Idot inodot Icirc icirc Iuml iuml Ntilde ntilde Ograve ograve Oacute oacute Ocirc ocirc Otilde otilde Ouml ouml Oslash oslash OElig oelig Scaron scaron szlig Ugrave ugrave Uacute uacute Ucirc ucirc Uuml uuml Yacute yacute Yuml yuml fnof real image weierp ell imath jmath Alpha alpha Beta beta Gamma gamma Delta delta Epsilon epsilon varepsilon Zeta zeta Eta eta Theta theta thetasym vartheta Iota iota Kappa kappa Lambda lambda Mu mu nu Nu Xi xi Omicron omicron Pi pi Rho rho Sigma sigma sigmaf varsigma Tau Upsilon upsih upsilon Phi phi varphi Chi chi acutex Psi psi tau Omega omega piv varpi partial alefsym aleph gimel beth dalet ETH eth THORN thorn dots cdots hellip middot iexcl iquest shy ndash mdash quot acute ldquo rdquo bdquo lsquo rsquo sbquo laquo raquo lsaquo rsaquo circ vert vbar brvbar S sect P para amp lt gt tilde slash plus under equal asciicirc dagger dag Dagger ddag nbsp ensp emsp thinsp curren cent pound yen euro EUR dollar USD copy reg trade minus pm plusmn times frasl colon div frac12 frac14 frac34 permil sup1 sup2 sup3 radic sum prod micro macr deg prime Prime infin infty prop propto not neg land wedge lor vee cap cup smile frown int therefore there4 because sim cong simeq asymp approx ne neq equiv triangleq le leq ge geq lessgtr lesseqgtr ll Ll lll gg Gg ggg prec preceq preccurlyeq succ succeq succcurlyeq sub subset sup supset nsub sube nsup supe setminus forall exist exists nexist nexists empty emptyset isin in notin ni nabla ang angle perp parallel sdot cdot lceil rceil lfloor rfloor lang rang langle rangle hbar mho larr leftarrow gets lArr Leftarrow uarr uparrow uArr Uparrow rarr to rightarrow rArr Rightarrow darr downarrow dArr Downarrow harr leftrightarrow hArr Leftrightarrow crarr hookleftarrow arccos arcsin arctan arg cos cosh cot coth csc deg det dim exp gcd hom inf ker lg lim liminf limsup ln log max min Pr sec sin sinh sup tan tanh bull bullet star lowast ast odot oplus otimes check checkmark ordf ordm cedil oline uml zwnj zwj lrm rlm smiley blacksmile sad frowny clubs clubsuit spades spadesuit hearts heartsuit diams diamondsuit diamond Diamond loz _  _   _    _     _      _       _        _         _          _           _            _             _              _               _                _                 _                  _                   _                    _]]
local entities = {}
for name in ENTITY_NAMES:gmatch("%S+") do entities[name] = true end
-- plain punctuation entities that Org also recognises
for _, name in ipairs { "nbsp", "space", "quad", "ensp", "emsp", "thinsp", "hyphen", "dash", "ndash", "mdash",
  "hellip", "dots", "sdot", "middot", "cdots", "ldots", "quot", "apos", "lsquo", "rsquo", "ldquo", "rdquo",
  "laquo", "raquo", "lsaquo", "rsaquo", "amp", "lt", "gt", "copy", "reg", "trade", "deg", "plusmn", "times",
  "divide", "frac12", "frac14", "frac34", "sup1", "sup2", "sup3", "micro", "para", "sect", "euro", "pound",
  "yen", "cent", "curren", "brvbar", "uml", "ordf", "ordm", "not", "shy", "macr", "acute", "cedil", "sup",
  "bull", "dagger", "Dagger", "permil", "prime", "Prime", "oline", "frasl", "image", "weierp", "real", "alefsym",
  "larr", "uarr", "rarr", "darr", "harr", "crarr", "lArr", "uArr", "rArr", "dArr", "hArr", "forall", "part",
  "exist", "empty", "nabla", "isin", "notin", "ni", "prod", "sum", "minus", "lowast", "radic", "prop", "infin",
  "ang", "and", "or", "cap", "cup", "int", "there4", "sim", "cong", "asymp", "ne", "equiv", "le", "ge", "sub",
  "sup", "nsub", "sube", "supe", "oplus", "otimes", "perp", "sdot", "lceil", "rceil", "lfloor", "rfloor",
  "lang", "rang", "loz", "spades", "clubs", "hearts", "diams" } do entities[name] = true end

for i = 1, 20 do entities["_" .. string.rep(" ", i)] = true end
function M.entity(name) return entities[name] end

return M
