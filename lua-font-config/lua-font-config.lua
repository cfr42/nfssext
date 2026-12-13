-- $Id: lua-font-config.lua 12261 2026-12-13 22:19:40Z cfrees $
-------------------------------------------------------------------------------
-------------------------------------------------------------------------------
do
  local name, rev, date = string.match(
    "$Id: lua-font-config.lua 12261 2026-12-13 22:19:40Z cfrees $", 
    "Id: ([a-z][a-z-]*)%.lua (%d%d*) (%d%d%d%d%-%d%d%-%d%d) ")
  luatexbase.provides_module({
    name      = name,
    date      = date,
    revision  = rev,
    version   = "v0.3.1",
  })
end

local lfc_cache_version = "v0.3.1"
-------------------------------------------------------------------------------
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- Cache format:
-------------------------------------------------------------------------------
--  lfc_cache ->  {{{
--    callbacks_smcp = {
--      <fullpath> = {
--        <line no.> = true,
--        ...,
--        fam = <nfss fam>,
--        rel = {<path>, ...},
--      },
--      ...,
--    },
--    incomplete = {
--      <nfss fam> = {
--        <line no.> = true,
--        ...,
--      },
--      ...,
--    },
--    meta_families = {
--      by_meta_fam = {
--        <meta-family> = {<nfss fam>, ...},
--        ...,
--      },
--      by_meta_math = {
--        <meta-family> = {<nfss fam>, ...},
--        ...,
--      },
--    },
--    resources = {
--      <full path> = {
--        features = {
--          gsub = {
--            lnum = true | false,
--            onum = true | false,
--            pnum = true | false,
--            smcp = true | false,
--            subs = true | false,
--            sups = true | false,
--            tnum = true | false,
--          },
--        },
--      },
--    },
--    <nfss fam> = {
--      complete = <boolean>,
--      fake_fd = {
--        {<series>, <shape>, <fullpath>, <subfont>, <cfg>} 
--        | {<series>, <shape>, {
--            <min>, <max>, <fullpath>, <subfont>
--          }, <cfg>}
--        | {<series>, <shape>, ssub = {<fam>, <series>, <shape>}}
--        | {<series>, <shape>, sub = {<fam>, <series>, <shape>}},
--        ...,
--      },
--      paths = <table of paths to font files>,
--      scalable = true | false,
--      typeset_mode = 0 | 1 [| 2? ]
--    }
--  }}}
-------------------------------------------------------------------------------
-------------------------------------------------------------------------------
-- locals {{{

-- imports {{{
local inspect                   = inspect
local is_writable, join         = file.is_writable, file.join
local isdir, isfile, mkdir      = lfs.isdir, lfs.isfile, lfs.mkdir
local get_functions_table       = lua.get_functions_table
local new_lua_function          = luatexbase.new_luafunction
-- string
local gsub, gmatch, match       = string.gsub, string.gmatch, string.match
local find, format, lower       = string.find, string.format, string.lower
-- table
local append, tohash, insert    = table.append, table.tohash, table.insert
local copy, count, fastcopy     = table.copy, table.count, table.fastcopy
local load, mirrored, sort      = table.load, table.mirrored, table.sort
local save, setmetatableindex   = table.save, table.setmetatableindex
local concat, serialize, unique = table.concat, table.serialize, table.unique
local sortedpairs               = table.sortedpairs
local flattened                 = table.flattened
-- tex | texio | token
local sprint, inputlineno       = tex.sprint, tex.inputlineno
local write_nl                  = texio.write_nl
-- Max Chernoff: ‘The Lua function token.scan_argument accepts a boolean argument (token.scan_argument(true) or token.scan_argument(false)) which determines whether to expand the TeX string argument’ (https://chat.stackexchange.com/transcript/message/69210787#69210787)
local create, param, set_lua    = token.create, token.scan_argument, token.set_lua
-- lpeg
local oneof, stripper, keeper       = lpeg.oneof, lpeg.stripper, lpeg.keeper
local firstofsplit, secondofsplit   = lpeg.firstofsplit, lpeg.secondofsplit
local Ct, splitat, lpeg_match       = lpeg.Ct, lpeg.splitat, lpeg.match
local checkedsplit                  = lpeg.checkedsplit
local patterns                      = lpeg.patterns
local p_comma, p_semicolon          = patterns.comma, patterns.semicolon
local p_is_sign, p_space            = patterns.sign, patterns.space
local p_equal, p_whitespace         = patterns.equal, patterns.whitespace
local p_colon                       = patterns.colon
-- }}}

-- ours {{{
-- Used for handling pre-config, but not sure this is either necessary or
--    wise.
local lfc   = lfc or {}

-- Used to store cache for access during run.
local lfc_cache

-- For emulation of babel's onchar = fonts.
local lfc_locales

-- Booleans
local lfc_callback_smcp_active  = false
local lfc_callback_data_active  = false
local lfc_callback_cache_active = false
local lfc_callback_babel_active = false

-- Strings
local function enquote(str) return format("%q", str) end

-- lpeg
local p_sign                = keeper(p_is_sign)
local p_unsign              = stripper(p_is_sign)
---@function fea_split(s_fea) {{{
---@param s_fea   <string>  List of semicolon or comma separated features
---@description Returns a table of structurally ‘normalised’ features.
---@example fea_split("script=dflt;language=dflt,+onum;pnum=true;-tlig;mode=node;+cv03=3;+cv03=2")
---@example -> {
---@example       ["script"]    = "dflt",
---@example       ["language"]  = "dflt",
---@example       ["onum"]      = "true",
---@example       ["pnum"]      = "true",
---@example       ["tlig"]      = "false",
---@example       ["mode"]      = "node"
---@example       ["+cv03"]     = {"3","2"},
---@example    }
local fea_split
do
  local p_semicolon_or_comma  = oneof(p_semicolon, p_comma)
  local p_key                 = firstofsplit("=")
  local p_value               = secondofsplit("=")
  local p_fea_split           = splitat(p_semicolon_or_comma, false)
  local tohash, fromhash      = table.tohash, table.fromhash
  function fea_split(s_fea) 
    local t_fea   = lpeg_match(Ct(p_fea_split), s_fea) 
    local t_norm  = {}
    for ind,feature in ipairs(t_fea) do
      local key, val = lpeg_match(p_key, feature), lpeg_match(p_value, feature)
      if not val then
        val = lpeg_match(p_sign, key)
        key = lpeg_match(p_unsign, key)
        val = val == "+" and "true" or (val == "-" and "false" or val)
      end
      if not t_norm[key] then
        t_norm[key] = val
      elseif val == "true" or val == "false" then t_norm[key] = val
      elseif type(t_norm[key]) == "string" then
        if t_norm[key] ~= val then t_norm[key] = {t_norm[key], val} end
      else
        insert(t_norm[key], val)
      end
    end
    for key,val in sortedpairs(t_norm) do
      local sign = lpeg_match(p_sign, key) or nil
      local name = lpeg_match(p_unsign, key)
      if sign then
        local unname = format("%s%s", sign == "+" and "-" or "+", name)
        if t_norm[unname] then
          local sub, add = t_norm[unnmae], t_norm[name]
          sub = type(sub) == "string" and {sub} or sub
          add = type(add) == "string" and {add} or add
          tohash(add)
          for n,v in ipairs(sub) do
            if add[v] then
              sub[n] = nil
              add[v] = nil
            end
          end
          fromhash(add)
          if #add == 0 then add = nil end
          if #sub == 0 then sub = nil end
        end
      end
    end
    return t_norm
  end
end
-- }}}

local str_onesize           = "<->"
local str_fea_default       = "mode=node;language=dflt;script=dflt;+tlig;"
local str_fea_base_default  = "mode=base;"
local str_fea_math_default  = "mode=base;language=dflt;script=math;"
local list_fea_default      = {language="dflt",mode="node",script="dflt",tlig="true"}
local list_fea_base_default = {mode="base"}
local list_fea_math_default = {language="dflt",mode="base",script="math"}
local str_fea_math_sf       = "ssty=1"
local str_fea_math_ssf      = "ssty=2"

local function hook_file_before(filename) 
  return {"file/", filename, "/before"} end

-- Single tokens
local tok_group_begin       = create(123, 1)
local tok_group_end         = create(125, 2)
local tok_declare_fam       = create("DeclareFontFamily")
local tok_declare_shape     = create("DeclareFontShape")
local tok_fontencoding      = create("fontencoding")
local tok_fontfamily        = create("fontfamily")
local tok_fontseries        = create("fontseries")
local tok_fontshape         = create("fontshape")
local tok_selectfont        = create("selectfont")
local tok_renewcommand      = create("renewcommand")
local tok_rmdefault         = create("rmdefault")
local tok_sfdefault         = create("sfdefault")
local tok_ttdefault         = create("ttdefault")
local tok_normalfont        = create("normalfont")
local tok_mdseries_rm       = create("mdseries@rm")
local tok_mdseries_sf       = create("mdseries@sf")
local tok_mdseries_tt       = create("mdseries@tt")
local tok_bfseries_rm       = create("bfseries@rm")
local tok_bfseries_sf       = create("bfseries@sf")
local tok_bfseries_tt       = create("bfseries@tt")

local tok_file_subs         = create("declare@file@substitution")
local tok_hook_gput_code    = create("hook_gput_code:nnn")

local tok_mathrm            = create("__lfc_set_mathrm:n")
local tok_mathsf            = create("__lfc_set_mathsf:n")
local tok_mathtt            = create("__lfc_set_mathtt:n")
local tok_mathrm_ver        = create("__lfc_set_mathrm:nnnnnn")
local tok_mathsf_ver        = create("__lfc_set_mathsf:nnnnn")
local tok_mathtt_ver        = create("__lfc_set_mathtt:nnnnn")

local tok_declare_m_scr_map = create("DeclareMathScriptfontMapping")
local tok_declare_lum_fnts  = create("__lfc_declare_lum_symbol_fonts:nnnn")
local tok_set_lum_fnts      = create("__lfc_set_lum_symbol_fonts:nnnn")
local tok_declaremathversion= create("DeclareMathVersion")
local tok_mathversion       = create("mathversion")
local tok_boldmath_inner    = create("boldmath ")
local tok_boldmath          = create("boldmath")
local tok_atnomath          = create("@nomath")
local tok_normalmath_inner  = create("normalmath ")
local tok_normalmath        = create("normalmath")

local tok_nohyphenchar      = create("__lfc_no_hyphenchar:")

-- Token lists
local toks_empty_n          = {tok_group_begin, tok_group_end}
local function embrace(arg) return {tok_group_begin, arg, tok_group_end} end
local toks_enc_tu          = embrace("TU")
local toks_file_empty      = embrace(".tex")
local toks_dot             = embrace(".")

---@function luafunction_to_cs(csname, fn, tex_global, protected) -- {{{
---@param csname      <string>    Macro to set/create.
---@param fn          <function>  Lua function.
---@param tex_global  <boolean>   Whether to create global macro.
---@param protected   <boolean>   Whether to create protected macro.
---@description Registers the Lua function fn in the table of functions and 
---@description   creates the macro \csname with the specified properties.
---@description tex_global, protected are optional, default to false. 
-- See exp-lua-fns.tex for example, explanation etc.
-- Simplification: Udi Fogiel:
--    https://chat.stackexchange.com/transcript/message/69209032#69209032
local function luafunction_to_cs(csname, fn, ...)

  local t = get_functions_table()

  local n = new_lua_function(csname)

  t[n] = fn

  set_lua(csname, n, ...)
end
-- }}}

-- }}}
-- }}}

-------------------------------------------------------------------------------
-------------------------------------------------------------------------------
-- logging fns {{{
local msg_debug, msg_assert, lfc_debug, lfc_log_level

local msg_level = {
  bug   = "Bug",
  err   = "Error",
  warn  = "Warning",
  info  = "Info",
  log   = "Log",
  debug = "Debug",
}
local msg_log_levels 
do
  local h = {
    "bug",
    "err",
    "warn",
    "info",
    "log",
    "debug",
  }
  msg_log_levels = table.hashed(h)
end

---@function msg_format(msg, level) {{{
---@param   msg   <string|table>    Message.
---@param   level <string>          Level as string.
---@status  internal
---@description Module specific logging format based on ltluatex.lua's.
local function msg_format(msg, level)
  local head = format("Package lfc %s: ", level)
  if type(msg) == "table" then 
    insert(msg, format("on input line %s", inputlineno))
  else
    msg = {tostring(msg), format("on input line %s.", inputlineno)}
  end
  -- this should ideally start (lfc)<space> 
  local cont = (gsub(gsub(head, ".", " "), "^(.....)", "\n(lfc)"))
  return format("%s%s", head, concat(msg, cont))
end
-- }}}

---@function msg(text, level) {{{
---@param   text      <string|table>  Message.
---@param   level     <string>        Minimum logging level for issuing message.
---@status  internal
local function msg(text, level)
  level = level or "log"
  level_n = msg_log_levels[level] or msg_log_levels.log
  if level_n > msg_log_levels[lfc_log_level] then return end
  if level ~= "debug" then
    write_nl(msg_format(text, msg_level[level]))
  elseif type(text) == "string" then
    write_nl(concat({"[lfc] ", msg_level[level], ":\t", text, "\n"}))
  else
    write_nl(concat({"[lfc] ", msg_level[level], ":\t", concat(text), "\n"},
      ""))
  end
  if level == "bug" then
    write_nl(msg_format({"Please report to",
      "\thttps://www.codeberg.org/cfr/nfssext/issues",
      "You can get more information using",
      "\t\\usepackage[debug]{lua-font-config}"}))
    error(1)
  elseif level == "err" then
    error(2)
  end
end
-- }}}

---@function lfc_log_inspect(...) {{{
-- Max Chernoff: https://chat.stackexchange.com/transcript/message/69252312#69252312.
-- Also from fontloader-l-lua.lua.
local function lfc_log_inspect(...)
  for ind=1,select("#", ...) do
    local thing = select(ind, ...)
    local kind = type(thing)
    write_nl("term and log", thing == nil and "nil" 
    or (kind == "string" and thing 
    or (kind == "table" and serialize(thing)
    or tostring(thing))))
  end
end
-- }}}
---@function msg_config(log_level, cfg) {{{
---@param     log_level   <string>  Logging level from choices.
---@param     cfg         <table>   Key-value configuration.
---@status    internal
local function msg_config(log_level, cfg)
  lfc_debug = (cfg and cfg.state) and true or false
  lfc_log_level = log_level or (lfc_debug and "debug" or "info")

  if lfc_debug then

    inspect = lfc_log_inspect
  
    function msg_assert(cond, text, level) assert(cond, (type(text) == "string" 
      and text) or concat(text)) end

    local cats = cfg.categories or {
      cache     = true,
      callback  = true,
      data      = true,
      defn      = true,
      doc       = true,
    }

    -- Debugging is typically enabled after the cache is read and the cache
    --    saved after the log is closed, so dump it to the log now if required.
    if cats.cache and lfc_cache ~= nil and #lfc_cache ~= 0 then
      inspect(lfc_cache)
    end

    local skipped_msg = {
      cache     = false,
      callback  = false,
      data      = false,
      defn      = false,
      doc       = false,
    }

    function msg_debug(m, cat, ...)
      if cat and not cats[cat] then 
        if not skipped_msg[cat] then
          msg({"Skipping debug messages for ", cat}, "debug") 
          skipped_msg[cat] = true
        end
        return 
      end
      cat = cat or "generic"
      msg({"[", cat, "] ", m}, "debug")
      local vargs = {...} -- Aaaarrrggghhh!!
      for _,i in ipairs(vargs) do inspect(i) end
    end

  else

    function msg_assert(cond, text, level) 
      if not cond then
        msg(text, level or "bug")
      end
    end

    function msg_debug(...) end

  end
end
-- }}}
msg_config(lfc.log_level, lfc.debug)
-- }}}

-------------------------------------------------------------------------------
-------------------------------------------------------------------------------
-- Max Chernoff: https://chat.stackexchange.com/transcript/message/69175678#69175678
-- Use ConTeXt's font name database code.
-------------------------------------------------------------------------------

---@mcsubstitute -- {{{

local names = require("lfc-context-font-syn")
-- Unconditionally load the font name database, regenerating it if
-- necessary.
names.load(false, false)
-- names.load(true, true)

-- }}}


-------------------------------------------------------------------------------
-------------------------------------------------------------------------------
-- late locals {{{
local cleanfilename = names.cleanfilename
local resolve = names.resolve
-- References the original function rather than the copy?
local lookup_font_file = fonts.names.lookup_font_file
-- local font_data = names.data
local font_data = names.get_data()
-- }}}

-------------------------------------------------------------------------------
-- Utilities for caching data
-------------------------------------------------------------------------------
---@function get_cache_path() -- {{{
---@description Returns fullname of module cache.
---@statue internal
local function get_cache_path()
  msg("Accessing cache ...", "debug")
  local path = (gsub(names.cache.writable, "^(.*/)[^/]+$", "%1" ))
  msg_assert(path ~= nil, "Cannot find place for cache!")
  if not isdir(join(path, "lfc")) then
    msg_assert(is_writable(path), {"Cache ", path, " not writable!"})
    msg_assert(mkdir(join(path, "lfc")), {"Cannot create cache ", path,
    "/lfc", " directory!"})
  end
  return join(path, "lfc", "lfc_cache.lua")
end
-- }}}

---@function read_cache()  -- {{{
---@param loc <string> Optional alternate full path for cache.
---@status internal
local function read_cache(loc)
  write_nl("[lfc] Reading cache ...")
  loc = loc or get_cache_path()
  local cache = isfile(loc) and load(loc) or {}
  if not cache.__version or cache.__version < lfc_cache_version then
    msg({"(Re)creating cache version ", lfc_cache_version, "."}, "log")
    cache = {
      __version = lfc_cache_version,
    }
  end
  cache.resources = cache.resources or {}
  cache.meta_families = cache.meta_families or {}
  cache.meta_families.by_meta_fam = cache.meta_families.by_meta_fam or {}
  cache.meta_families.by_meta_math = cache.meta_families.by_meta_math or {}
  msg_debug("Read cache state:\n", "cache", cache)
  return cache
end
-- }}}

---@function write_cache() -- {{{
local function write_cache()
  msg("Writing cache ...", "debug")
  if lfc_cache then
    local loc = get_cache_path()
    msg_debug("Saving cache state:\n", "cache", lfc_cache)
    -- Duplicates data referenced by pointers/links/whatever they are.
    save (loc, lfc_cache)
  end
end
-- }}}

-------------------------------------------------------------------------------
-- Lookup utilities
-------------------------------------------------------------------------------
---@function get_font_data(targ[, force]) -- {{{
---@param fnt     <string>  Font name/family/etc. to resolve.
---@param force   <boolean> Whether to force re-generation if .fd found.
-- @description Resolves a font specification and turns the family name into
-- @description    an .fd file name
-- @description If the file exists, records this and returns the metadata
-- @description If not, returns a table of font data, too
local function get_font_data(fnt, force)
  if fnt == nil then return nil end

  -- For return
  local f = {
    metadata = {}
  }
  local fam_meta

  -- Check for exact family match.
  local ff = font_data.families[fnt]

  if ff then
    -- We don't use the data, as it isn't very good.
    -- But we can bypass the longer search by filename/partial match.
    fam_meta = fnt

  else
    -- Gets file name.
    -- Should this be before or after the search below?
    --    - Which is fastest? Guessing this one ...
    ff = resolve(fnt)

    if ff then 
      -- We still have to get the family, but this should already be 
      --    in the data.
      ff = cleanfilename(ff)

      local ff_ext = file.suffix(ff)
      local ff_nameonly = file.nameonly(ff)

      if ff_ext and ff_nameonly and font_data.mappings[ff_ext][ff_nameonly] then
        fam_meta = font_data.mappings[ff_ext][ff_nameonly].familyname
        f.metadata.ext = ff_ext
      end
    end

    -- If we still have no match ...
    if not fam_meta then
      -- Iterate through the known families, checking if the name begins
      --    with the target i.e. search for '^${fnt}', ignoring any tail.
      for _,i in ipairs(font_data.sorted_families) do
        if find(i, "^" .. fnt) then 
          -- This should be the shortest match, which is hopefully 
          --    a reasonable guess.
          fam_meta = i[1].familyname
          break
        end
      end
    end
  end

  -- If we still find nothing, rhodd y ffidl yn y tor ...
  if not fam_meta then return nil end

  f.metadata.fam_meta = fam_meta

  -- Return extension (if known), family name and either fd file or font data.

  local metadata = f.metadata

  local fd = concat({"tu", fam_meta, ".fd"})
  metadata.fd = fd
  local fd_file = kpse.find_file(fd, "tex") 
  -- If an .fd for family exists, use unless force was used.
  if fd_file and not force then
    metadata.fd_file = fd_file
    return f
  end

  -- We prefer cached even if we have data, as cached will be processed.
  local cached
  if not force then
    cached = lfc_cache.meta_families.by_meta_fam[fam_meta] or
    lfc_cache.meta_families.by_meta_math[fam_meta]
  else
    lfc_cache.meta_families.by_meta_fam[fam_meta] = nil
    lfc_cache.meta_families.by_meta_math[fam_meta] = nil
  end
  metadata.hash_key  = fam_meta

  -- If a cached emulated .fd exists, we're done.
  if cached then
    metadata.cached = cached
    msg_debug("Returning cached data:", "data", f)
    return f
  end

  -- If not, get font data for family.

  -- Returns indexed list, limited coverage.
  -- local data = font_data.families[fam_meta]

  msg({"get_font_data() :: search term: ", fam_meta}, "debug")

  -- Returns key-val list, wider coverage.
  local data = names.list(fam_meta .. ".*",false,true)
  if data == nil then return nil end

  msg_debug("get_font_data() :: data:", "data", data)

  -- Unfortunately, the returned names are strange.
  -- Worse, different fonts get the same name, so some silently vanish.

  local data_fams, data_by_cleanfilename = {}, {}
  for _,datum in pairs(data) do
    insert(data_fams, datum.familyname)
  end
  for _,famname in ipairs(data_fams) do
    local t = font_data.families[famname]
    for _,fntdata in pairs(t) do
      fntdata.fullpath = lookup_font_file(fntdata.filename)
      data_by_cleanfilename[fntdata.cleanfilename] = fntdata
    end
  end

  -- Belt and braces ... and still don't get 100% of e.g. newcomputermodern,
  --    due to the wonky metadata.
  for name, fdata in pairs(data) do
    local cname = fdata.cleanfilename
    if data_by_cleanfilename[cname] == nil then
      fdata.fullpath = lookup_font_file(fdata.filename)
      data_by_cleanfilename[cname] = fdata
    end
  end

  msg_debug("get_font_data() :: data_by_cleanfilename:", "data", 
    data_by_cleanfilename)

  -- -- names.list returns duplicate names for some font files.
  -- -- This de-duplicates the list, though I wonder if there's a better method?
  -- local data_by_filename = {}
  --
  -- -- One would prefer to use index IDs here, but I'm not sure how to get that
  -- --  in a nice way.
  -- for name, fdata in pairs(data) do
  --   -- choice of name is arbitrary
  --   data_by_filename[fdata.filename] = data_by_filename[fdata.filename] or name
  -- end
  --
  -- msg_debug("get_font_data() :: data_by_filename:", "data", data_by_filename)
  --
  -- -- ‘In place’ doesn't mean what you think :(.
  -- data_by_filename = mirrored(data_by_filename)
  --
  -- msg_debug("get_font_data() :: data_by_filename (mirrored):", "data", data_by_filename)

  -- -- Discard dupes -- ??????
  -- -- Data doesn't include full paths, so add these now.
  -- for name, fdata in pairs(data) do
  --   if data_by_filename[name] == nil then -- ?????
  --     data[name] = nil
  --   elseif fdata.fullpath == nil then
  --     -- Gets full path from file name.
  --     fdata.fullpath = lookup_font_file(fdata.filename)
  --   end
  -- end

  -- f.data = data
  f.data = data_by_cleanfilename

  msg_debug("Returning fresh data:", "data", f)

  return f
end 
-- }}}

---@function resolve_one(fnt) {{{
---@param fnt <string>
---@description Returns full path if found; o/w nil.
---@description This was written for the custom config function.
---@description That has gone, but this should probably get a different
---@description   interface to allow single lookups.
local function resolve_one(fnt)
  if not fnt then return nil end
  fnt = resolve(fnt)
  msg_assert(fnt, {"Invalid font specification: ", fnt, "."}, "warn")
  return (fnt and lookup_font_file(fnt)) or nil
end
-- }}}

-------------------------------------------------------------------------------
-- Tables to translate db descriptors for context into 
-- LaTeX NFSS identifiers from fntguide
-------------------------------------------------------------------------------
local weights = { -- {{{
--[[
  ul Ultra Light
  el Extra Light
  l Light
  sl Semi Light
  m Medium (normal)
  sb Semi Bold
  b Bold
  eb Extra Bold
  ub Ultra Bold
--]]
  ultralight = "ul",
  extralight = "el",
  semilight = "sl",
  semi = "sl",  
  light = "l",
  regular = "m",
  normal = "m",
  medium = "f", -- deviant
  book = "k",   -- deviant
  mediumbold = "sb",
  demi = "db",
  semibold = "sb",
  demibold = "db",
  bold = "b",
  bol = "b",
  black = "eb",
  heavy = "eb",
  extrabold = "eb",
  ultra = "ub",
  ultrabold = "ub",
} -- }}}
local widths  = { -- {{{
--[[
uc Ultra Condensed 50%
ec Extra Condensed 62.5%
c Condensed 75%
sc Semi Condensed 87.5%
m Medium 100%
sx Semi Expanded 112.5%
x Expanded 125%
ex Extra Expanded 150%
ux Ultra Expanded 200%
--]]
  ultracondensed  = "uc",
  extracondensed  = "ec",
  thin = "c",
  cond = "c",
  condensed = "c",
  semicondensed = "sc",
  normal = "m",
  book = "m",
  medium = "m",
  semiexpanded = "sx",
  expa = "x",
  expanded = "x",
  extraexpanded = "ex",
  ultraexpanded = "ux",
} -- }}}

local styles = { -- {{{
--[[
  n     Normal (that is ‘upright’ or ‘roman’)
  it    Italic
  sl    Slanted (or ‘oblique’)
scit  Caps and small caps italic
scsl  Caps and small caps slanted
sw    Swash
ssc Spaced caps and small caps
--]]
  normal = "n",
  regular = "n",
  roman = "n",
  italic = "it",
  oblique = "sl",
  slanted = "sl",
  reverseitalic = "ri",
  reverseoblique = "ro",
  uprightitalic = "ui",
  outline = "o",
  -- Following are for UI only
  upright = "n",
  -- italicsmallcaps = "scit",
  -- obliquesmallcaps = "scsl",
  -- swash = "sw",
} -- }}}
local variants = { -- {{{
--[[
  sc    Caps and small caps
--]]
  normal = "n",
  -- oldstyle = "oldstyle",
  smallcaps = "sc",
} -- }}}

-------------------------------------------------------------------------------
-- Parsers
-- parse_spec() parse_nfss() prepare_fake_fd() parse_fea()
-------------------------------------------------------------------------------
--- {{{
---@function parse_spec -- {{{
---@param kind:       'weights' | 'variants' | 'widths' | 'styles'
---@param descriptor: weight | width | variant | style as given in db
-- @description Turns a descriptor into a LaTeX NFSS identifier; warns if unknown
local function parse_spec(kind, descriptor)
  local spec = kind[descriptor]
  if spec ~= nil then return spec 
  else
    msg({descriptor, " not a valid value."})
    return descriptor
  end
end
-- }}}

---@function parse_nfss(nfss_rep1, nfss_rep2, nfss_default_rep) -- {{{
---@param   nfss_rep1         nfss_weight | nfss_variant
---@param   nfss_rep2         nfss_case   | nfss_style
---@param   nfss_default_rep  m           | n
local function parse_nfss(nfss_rep1, nfss_rep2, nfss_default_rep)
  local nfss_rep
  -- ‘m’ must not be combined, as of the 2020 changes, so ‘mb’ is
  --    not allowed
  -- Likewise ‘n’, but I never saw anybody combine this, so nothing broken
  if nfss_rep1 == nfss_default_rep then
    nfss_rep = nfss_rep2
  elseif nfss_rep2 == nfss_default_rep then
    nfss_rep = nfss_rep1
  else 
    nfss_rep = format("%s%s", nfss_rep1, nfss_rep2)
  end
  return nfss_rep
end
-- }}}

---@function prepare_fake_fd(fam, fam_data, typeset_mode, force) {{{
---@description Returns a table of tables
---@description Each table uses fam[-suffix] containing lines 
---@description   suitable for emulating an .fd file
---@param fam           <string>  NFSS family
---@param fam_data      <table>   Sorted data for fonts
---@param typeset_mode  <int>     0 (text) | 1 (math) | 2 (symbol - ignored)
---@param force         <boolean>
---@status internal
-- Should be split??
local function prepare_fake_fd(fam, fam_data, typeset_mode, force) 
  force = force or false
  typeset_mode = typeset_mode or 0
  msg(concat({"Preparing fake_fd for ", fam, " (typeset_mode ", typeset_mode,
    force and ", force)" or ")"}), "info")

  lfc_cache[fam] = lfc_cache[fam] or {}

  if lfc_cache[fam].fake_fd and not force then

    if typeset_mode ~= 1 then return lfc_cache[fam].fake_fd
    elseif lfc_cache.meta_families.by_meta_math[fam] then 
      local t = lfc_cache.meta_families.by_meta_math[fam]
      for ind,mfam in ipairs(t) do
        t[ind] = lfc_cache[mfam].fake_fd
        if not t[ind] then 
          msg(concat({"Missing defns for ", mfam, " (family ", fam, ").\n\z
            This should not really happen, but I will try to recover."}))
          goto math_awol 
        end
      end
      if not #t == 3 then 
        msg("Not exactly 3 maths families!", "warn") 
        goto math_awol
      end
      return t[1], t[2], t[3]
    else
      msg(concat({"Missing maths family for ", fam, ". Regenerating data."}))
    end
  end
  :: math_awol ::

  lfc_cache[fam].paths = lfc_cache[fam].paths or {}
  local path_list = lfc_cache[fam].paths

  local resources = lfc_cache.resources

  local fake_fd = {}

  lfc_cache[fam].complete = true

  local scalable = true

  local curr_line = 0
  local function fake_fd_insert(s)
    curr_line = curr_line + 1
    insert(fake_fd, s)
  end
  local function add_path(p)
    insert(path_list, p)
  end

  local std_series = {b = {}, bx = {}}

  -- sortedpairs for log consistency
  for series,series_data in sortedpairs(fam_data) do

    local std_lines = {n = 0, it = 0, sl = 0, scit = 0, scsl = 0}

    for shape,fnts in pairs(series_data) do

      msg(concat({"Processing font(s) for ", series, " and ", shape}), "info")

      msg_assert(#fnts ~= 0, "The number of fonts should never be zero!")

      -- Add path to list for family and add callback if needed.
      for _,ff in ipairs(fnts) do add_path(ff.fullpath) end

      if #fnts == 1 then

        -- Need an empty entry for cfg mods e.g. +smcp; etc.
        fake_fd_insert({series, shape, enquote(fnts[1].fullpath),
          fnts[1].subfont or 0, ""})

      else

        sort(fnts, 
        function(a, b)
          if a.nfss_hash ~= b.nfss_hash then
            local amin = tonumber(a.minsize) or tonumber(a.designsize) 
            local bmin = tonumber(b.minsize) or tonumber(b.designsize) 
            if amin < bmin then return true 
            elseif bmin < amin then return false
            else
              local amax = tonumber(a.maxsize) or tonumber(a.designsize)
              local bmax = tonumber(b.maxsize) or tonumber(b.designsize)
              if amax < bmax then return true end
            end
          end
          return false
        end)

        local hash_last = 0
        local ssubs = {}
        local max_max = 0
        local min_min
        local opt_size = false

        for shape_data,fnt in ipairs(fnts) do
          local min, max
          local pre = ""
          if fnt.nfss_hash == hash_last then
            pre = "%% "
            msg({"Duplicate fonts found: hash ", 
            hash_last, " for family ", fam})
          end

          if shape_data == 1 then min = ""
          else
            min = fnt.minsize and fnt.minsize/10 or fnt.designsize 
            and fnt.designsize/10 or ""
          end
          if shape_data == #fnts then 
            max = ""
          else
            max = fnt.maxsize and fnt.maxsize/10 or fnt.designsize and 
            fnt.designsize/10 or ""
          end

          if min == max then
            min = ""
            max = ""
          end

          -- Needed to reinsert scaling if duplicate fonts
          if min ~= "" or max ~= "" then opt_size = true end

          insert(ssubs, {format("<%s-%s>", min, max),
            enquote(fnt.fullpath), fnt.subfont or 0 })

          hash_last = fnt.nfss_hash

          -- In case there are just 2 sizes, as opposed to a range, we need 
          --    to undo the "" setting to avoid discarding optical sizes 
          --    completely.
          min = fnt.minsize or fnt.designsize or 0
          max = fnt.maxsize or fnt.designsize or 0

          max_max = (max > max_max) and max or max_max
          min_min = min_min or min
          min_min = (min < min_min) and min or min_min

        end

        -- Is this necessary? 
        -- If not, could also discard the last part of the loop ...
        if max_max == 0 or not min_min then opt_size = false
        elseif max_max == min_min then opt_size = false
        end

        if opt_size then
          -- We need an empty cfg at the end to hold transformations
          -- such as smcp.
          fake_fd_insert({series, shape, fastcopy(ssubs), ""})
          scalable = false
        else
          for _,i in ipairs(ssubs) do
            -- Need empty placeholder for cfg.
            fake_fd_insert({series, shape, i[2], i[3], ""})
          end
          msg({"Apparent duplicates for ", fam, "/", series,
          "/", shape, "."})
        end

      end

      if typeset_mode == 0 then

        msg("(prepare_fake_fd) typeset_mode is 0", "debug")

        if shape == "n" then std_lines.n = curr_line 
        elseif shape == "it" then std_lines.it = curr_line
        elseif shape == "sl" then std_lines.sl = curr_line
        elseif shape == "scit" then std_lines.scit = curr_line
        elseif shape == "scsl" then std_lines.scsl = curr_line
        end

        if series == "b" and not fam_data.bx then
          if #series_data[shape] == 1 then
            fake_fd_insert({"bx", shape, ssub = {"b", shape}})
          else
            local reuse_line = fake_fd[curr_line]
            fake_fd_insert({"bx", shape, reuse_line[3], reuse_line[4], reuse_line[5]})
          end
        elseif series == "bx" and not fam_data.b then
          if #series_data[shape] == 1 then
            fake_fd_insert({"bx", shape, ssub = {"b", shape}})
          else
            local reuse_line = fake_fd[curr_line]
            fake_fd_insert({"b", shape, reuse_line[3], reuse_line[4], reuse_line[5]})
          end
        end

      end
    end

    if typeset_mode == 0 then
      -- For text fonts, check for missing basic shapes
      msg("(prepare_fake_fd) typeset_mode is 0", "debug")

      if series_data.it == nil then
        if series_data.sl ~= nil then
          if #series_data.sl == 1 then
            fake_fd_insert({series, "it", ssub = {series, "sl"}})
          else
            local reuse_line = fake_fd[std_lines.sl]
            fake_fd_insert({series, "it", reuse_line[3], reuse_line[4], reuse_line[5]})
          end
        end
      elseif series_data.sl == nil then
        if #series_data.it == 1 then
          fake_fd_insert({series, "sl", ssub = {series, "it"}})
        else
          local reuse_line = fake_fd[std_lines.it]
          fake_fd_insert({series, "sl", reuse_line[3], reuse_line[4], reuse_line[5]})
        end
      end

      local trans = { sc = "n", scit = "it", scsl = "sl" }
      for to_shape,base_shape in pairs(trans) do
        if series_data[to_shape] == nil and series_data[base_shape] then

          if not (std_lines[base_shape] > 0) then
            msg({"No std_lines for ", base_shape, "."})
            goto trans_skip
          end

          local curr_path = series_data[base_shape][1].fullpath

          local checked_and_smcp = false

          if lfc_cache.resources[curr_path] then
            local rsc = lfc_cache.resources[curr_path]
            if rsc.features and rsc.features.gsub and rsc.features.gsub.smcp then
              checked_and_smcp = true
            else
              -- We've checked and it doesn't have smcp, so skip the rest.
              goto trans_skip
            end
          end

          local line_no = curr_line + 1

          -- Temporary defn
          -- This may get replaced when the font is used:
          --    - if +smcp, retain spec
          --    - if not, replaced by blank line
          -- This works better than an initial subs or blank and 
          --  _seems_ not to error???
          local line_mod = fastcopy(fake_fd[std_lines[base_shape]])
          if type(line_mod[3]) == "table" then
            -- Optical sizes.
            line_mod[4] = "+smcp"
          else
            -- Single size, so subfont is at index 4.
            line_mod[5] = "+smcp"
          end
          line_mod[2] = to_shape
          fake_fd_insert(line_mod)

          -- We haven't checked, so the addition may be wrong.
          if not checked_and_smcp then 
            lfc_cache[fam].complete = false

            lfc_cache.incomplete = lfc_cache.incomplete or {}
            lfc_cache.incomplete[fam] = lfc_cache.incomplete[fam] or {}
            lfc_cache.incomplete[fam][line_no] = true

            lfc_cache.callbacks_smcp = lfc_cache.callbacks_smcp or {}
            lfc_cache.callbacks_smcp[curr_path] = {
              fam = fam,
              [line_no] = true,
            }
            if #series_data[base_shape] > 1 then 
              local tmp = lfc_cache.callbacks_smcp[curr_path]
              tmp.related = { curr_path }
              for curr = 2, #series_data[base_shape] do
                lfc_cache.callbacks_smcp[curr_path] = tmp
                insert(tmp.related, curr_path)
              end
            end
          end
        end
        :: trans_skip ::
      end

      if series_data.scit == nil then
        if series_data.scsl ~= nil then
          if #series_data.scsl == 1 then
            fake_fd_insert({series, "scit", ssub = {series, "scsl"}})
            fake_fd_insert({series, "si", ssub = {series, "scit"}})
          else
            local reuse_line = fake_fd[std_lines.scsl]
            fake_fd_insert({series, "scit", reuse_line[3], reuse_line[4], reuse_line[5]})
            fake_fd_insert({series, "si", reuse_line[3], reuse_line[4], reuse_line[5]})
          end
        end
      elseif series_data.scsl == nil then
        if #series_data.scit == 1 then
          fake_fd_insert({series, "scsl", ssub = {series, "scit"}})
          fake_fd_insert({series, "si", ssub = {series, "scsl"}})
        else
          local reuse_line = fake_fd[std_lines.scit]
          fake_fd_insert({series, "scsl", reuse_line[3], reuse_line[4], reuse_line[5]})
          fake_fd_insert({series, "si", reuse_line[3], reuse_line[4], reuse_line[5]})
        end
      else 
        if #series_data.scit == 1 then
          fake_fd_insert({series, "si", ssub = {series, "scit"}})
        else
          local reuse_line = fake_fd[std_lines.scit]
          fake_fd_insert({series, "si", reuse_line[3], reuse_line[4], reuse_line[5]})
        end
      end

      -- Other possibilities:
      --    - Auto-generate fds for different figure styles?
      --    - Swash/alternates?
      --    - How does this do with .ttc or variable fonts?

      -- It is (relatively) cheap to create additional families once the base
      --  case is done, if features can be inferred on loading.
      -- But I'm not sure how that would work for families, as opposed to 
      --  shapes?
    end
  end

  lfc_cache[fam].paths = unique(path_list)

  lfc_cache[fam].fake_fd = fake_fd
  lfc_cache[fam].scalable = scalable
  lfc_cache[fam].typeset_mode = typeset_mode


  -- This probably would be better wrapped into a mechanism to handle variants.
  -- ^^ Nah?

  local fake_fd_sf, fake_fd_ssf

  if typeset_mode == 1 then

    msg("(prepare_fake_fd) typeset_mode is 1", "info")

    local sf, ssf = format("%s-sf", fam), format("%s-ssf", fam)
    msg(concat({"Emulating ", sf, " and ", ssf, "."}), "log")

    -- We need extra cache data for maths families so that cache look-up
    -- catches scripts.
    lfc_cache.meta_families.by_meta_math[fam] = {fam, sf, ssf}
    lfc_cache[sf] = {}
    lfc_cache[ssf] = {}

    fake_fd_sf = fastcopy(fake_fd)
    fake_fd_ssf = fastcopy(fake_fd)

    for _,line in ipairs(fake_fd_sf) do
      if not line.ssub and not line.sub then
        if type(line[3]) == "string" then 
          line[5] = str_fea_math_sf
        else
          msg_assert(type(line[3]) == "table")
          line[4] = str_fea_math_sf 
        end
      end
    end
    for _,line in ipairs(fake_fd_ssf) do
      if not line.ssub and not line.sub then
        if type(line[3]) == "string" then 
          line[5] = str_fea_math_ssf
        else
          msg_assert(type(line[3]) == "table")
          line[4] = str_fea_math_ssf 
        end
      end
    end

    lfc_cache[sf].fake_fd = fake_fd_sf
    lfc_cache[ssf].fake_fd = fake_fd_ssf

    for i,j in pairs(lfc_cache[fam]) do
      if not lfc_cache[sf][i] then lfc_cache[sf][i] = j end
      if not lfc_cache[ssf][i] then lfc_cache[ssf][i] = j end
    end
    
  end

  return fake_fd, fake_fd_sf, fake_fd_ssf
end
-- }}}

---@table fea_text, fea_math, fea_base {{{
local fea_text = {
  fea_ignore = {
    calt          = "true",
    kern          = "true",
    language      = "dflt",
    liga          = "true",
    lnum          = "true",
    mode          = "node",
    rlig          = "true",
    script        = "dflt",
    tlig          = "true",
    tnum          = "true",
  },
  fea_known = {
    c2pc          = true, 
    c2sc          = true, 
    calt          = true, 
    case          = true, 
    clig          = true, 
    cpsp          = true, 
    cswh          = true, 
    dlig          = true, 
    falt          = true, 
    fina          = true, 
    frac          = true,
    hist          = true, 
    hlig          = true, 
    jalt          = true, 
    kern          = true, 
    liga          = true, 
    lnum          = true,
    onum          = true,
    pcap          = true,
    pnum          = true,
    rand          = true,
    rlig          = true, 
    sinf          = true,
    subs          = true,
    sups          = true,
    swsh          = true,
    titl          = true,
    tlig          = true,
    tnum          = true,
    unic          = true,
    zero          = true,
  },
  fea_lookup = {
    figures       = {
      "lnum",
      "onum",
      "pnum",
      "subs",
      "sups",
      "tnum",
    },
    -- script    = {default = "dflt", latin = "ltn"},
    -- language    = {
    -- },
    mode       = {
      harfbuzz      = "harf",
      node          = nil,
    },
    -- script      = {
    -- },
  },
}
local fea_math = {
  fea_ignore = {
    figures       = "*",
    language      = "*",
    mode          = "*",
    script        = "*",
  },
  fea_known  = {},
  fea_lookup = {},
}
local fea_base = {
  fea_ignore = {
    language      = "dflt",
    mode          = "base",
    script        = "dflt",
  },
  fea_known   = fea_text.fea_known,
  fea_lookup  = {
    figures = fea_text.fea_lookup.figures,
    mode    = {
      harfbuzz  = "harf",
    },
  },
}
-- }}}
-- ---@function parse_fea(fea) {{{
-- ---@param       <string>    fea
-- ---@param       <int>       typeset mode
-- ---@return      (string) <feature spec.>, (string) <suffix> or nil
-- ---@description Normalises feature spec. for loader.
-- ---@description Constructs suffix for family name.
-- local function parse_fea(fea, mode)
--   local mode = mode or 0
--   local fea_default, fea_lookup, fea_ignore, fea_known
--   if mode == 0 then
--     fea_default, fea_lookup, fea_ignore, fea_known = str_fea_default,
--       fea_text.fea_lookup, fea_text.fea_ignore, fea_text.fea_known
--   elseif mode == 1 then
--     fea_default, fea_lookup, fea_ignore, fea_known = str_fea_math_default,
--       fea_math.fea_lookup, fea_math.fea_ignore, fea_math.fea_known
--   else 
--     msg_assert(mode == 2, concat({"Unrecognised mode ", mode, "!"}), "bug")
--     fea_default, fea_lookup, fea_ignore, fea_known = str_fea_base_default,
--       fea_base.fea_lookup, fea_base.fea_ignore, fea_base.fea_known
--   end
--   if not fea then return fea_default, nil end
--   local t_fea = fea_split(lower(tostring(fea)))
--   local suffix = mode ~= 2 and {} or {"-base"}
--   local cat_suffix
--   -- Paid â cheisio leihau nifer o dablau yma!!!
--   local t_feat = {}
--   -- sortedpairs for regression testing ...
--   for key,val in sortedpairs(t_fea) do
--     if key == "" then
--       t_fea[key] = nil
--     elseif fea_ignore[key] and (fea_ignore[key] == val
--       or fea_ignore[key] == "*") then 
--       t_fea[key] = nil
--       -- Need so that fonts like Alegreya work with e.g. +lnum, since it isn't
--       --  default. 
--       -- TODO Fix maths alphabets!!
--       insert(t_feat, format("%s=%s;", key, val))
--     elseif fea_known[key] then
--       insert(t_feat, format("%s=%s;", key, val))
--     elseif find(key, "^+cv%d%d$") or find(key, "^[+-]nalt$") or 
--       find(key, "^[+-]salt$") then insert(t_feat, format("%s=%s;", key, val))
--     elseif find(key, "^[+-]ss%d%d$") then
--       insert(t_feat, key .. ";")
--     else
--       local code= fea_lookup[key]
--       if code then
--         local c = code[val]
--         if c then
--           t_fea[key]  = nil
--           t_fea[c] = "true"
--           insert(t_feat, format("%s=true;", c))
--         else 
--           insert(t_feat, format("%s=%s;", key, val)) 
--         end
--       else
--         insert(t_feat, format("%s=%s;", key, val)) 
--       end
--     end
--   end
--   fea = concat(t_feat)
--   -- According to fntguide, these should use the autoinst suffixes,
--   -- but this makes things really awkward because then (mapping to 
--   -- nfssext) we have
--   --    LF      \plstyle
--   --    TLF     \tlstyle
--   --    OsF     \postyle
--   --    TOsF    \tostyle
--   -- But, as the font loader code points out, tnum and lnum are 
--   -- supposed to be default, onum and pnum should be variants.
--   -- So the above is very awkward to implement for opentype fonts.
--   -- Nor does it make much sense in terms of historical norms, since
--   -- LaTeX always uses tabular by default.
--   -- And I really want the no-feature form to get no suffixes here
--   -- as that seems much easier to understand, from a user perspective.
--   -- Moreover, I really want these either split or Berry.
--   -- Berry would be easier, but split does less violence to Frank's
--   -- decrees, so let's see how that works.
--   --      -prop   \pstyle   aka 2
--   --      -osf    \ostyle   aka j
--   -- autoinst doesn't give anything for subscript/superscript, but 
--   -- uses Sup for superiors and Numr, Dnom for fractions.
--   --      -subs   aka 0
--   --      -sups   aka 1
--   -- And we hereby decree, with no authority whatsoever that -prop
--   -- precede -osf, following Berry, if both apply.
--   if mode ~= 1 then
--     if t_fea.sups then cat_suffix = "-sups" 
--     elseif t_fea.subs then cat_suffix = "-subs"
--     else
--       -- prop before osf b/c 2j
--       if t_fea.pnum then cat_suffix = "-prop" end
--       if t_fea.onum then 
--         cat_suffix = cat_suffix and format("%s-osf", cat_suffix) or "-osf"
--       end
--     end
--     for _,i in ipairs(fea_lookup.figures) do t_fea[i] = nil end
--   end
--   if mode == 0 then
--     if t_fea.tlig  == "false" then insert(suffix, "-notlig") end
--     if t_fea.liga  == "false" then insert(suffix, "-noliga") end
--     t_fea.tlig = nil
--     t_fea.liga = nil
--   end
--   for key,val in sortedpairs(t_fea) do
--     if val == "true" or val == "false" then
--       insert(suffix, format("-%s%s", val == "true" and "" or "no", key))
--     else
--       insert(suffix, format("-%s:%s", key, val or ""))
--     end
--   end
--   if #suffix > 0 then 
--     suffix = concat(suffix)
--     cat_suffix = cat_suffix and format("%s%s", cat_suffix, suffix) or suffix
--   end
--   return fea, cat_suffix
-- end
-- -- }}}
--- }}}

-------------------------------------------------------------------------------
-- Manage font definition files, cache, callbacks etc.
-- write_declare_shape()  add_callback_smcp()
-- add_callback_data()  add_callback_cache()
-------------------------------------------------------------------------------
--- {{{

---@function write_declare_shape(fam, pre, line, post, fea [, size_spec]) {{{
---@param fam       <string>  for use in subs lines, should inc. suffix
---@param pre       <table>   of toks/strings e.g. \DeclareFontShape{<fam>}{<enc>}
---@param line      <table>   rep. font spec  e.g. {<series>}, {<shape>}, ... 
---@param post      <table>   of toks/strings e.g. {}
---@param fea       <string>  of features e.g. "mode=node;script=dflt;+tlig+"
---@param size_spec <string>  e.g. "<-5.0>" or "<->s*" etc.
---@Description Returns table of (tables of) toks/strings for a font shape
---@Description declaration. <line> may include ["sub"] or ["ssub"].
local function write_declare_shape(fam, pre, line, post, fea, size_spec) 

  msg({"Preparing line for ", fam, "."}, "debug")

  msg_assert(fam and pre and line and post, 
    "Partial or no spec to write. This should never happen!")

  -- fea should be a table?

  size_spec = size_spec or str_onesize

  local out = {pre}
  local kind = line[3] and type(line[3]) or nil

  if kind then
    if kind == "string" then
      fea = (line[5] ~= "") and format("%s%s;", fea, line[5]) or fea
    else
      msg_assert(kind == "table", {"Unexpected type ", kind, "!"})
      fea = line[4] ~= "" and format("%s%s;", fea, line[4]) or fea
    end
  end

  local function toks_font_spec(fnt, subfnt)
    return subfnt == 0 and { "\"[", fnt, "]:", fea, "\"" } or  
      { "\"[", fnt, "]:(", subfnt, ")", fea, "\"" }
  end

  -- series
  append(out, embrace(line[1]))
  -- shape
  append(out, embrace(line[2]))

  if line[3] then


    if kind == "string" then 

      -- Simple case: {<-> "[<path>]":           <features>"}
      --          or: {<-> "[<path>]":(<subfont>)<features>"}
      append(out, { tok_group_begin, size_spec, toks_font_spec(line[3], 
        line[4]), tok_group_end })

    else 

      -- Otherwise: {
      --              <min-max> "[<path>]":           <features>"
      --       (or)   <min-max> "[<path>]":(<subfont>)<features>"
      --              ...
      --             }
      insert(out, tok_group_begin)

      for _,item in ipairs(line[3]) do
        append(out, {item[1], toks_font_spec(item[2], item[3])}) 
      end

      insert(out, tok_group_end)
    end

  else
    -- Else we must have a substitution - silent or o/w.
    msg_assert(line.sub or line.ssub, "Malformed line!")
    local subst = line.sub or line.ssub

    append(out, {
      tok_group_begin, str_onesize, line.ssub and "ssub*" or "sub*",
      fam, "/", subst[1], "/", subst[2], tok_group_end })
  end

  -- hyph or whatever
  insert(out, post)

  return out

end
-- }}}

---@function add_callback_cache() {{{
---@description This writes the cache at the end of the run.
---@description It should probably be done from LaTeX, though?
---@description Here the debugging is lost as the .log is closed already.
---@description The manual ominously warns ‘Use it at your own risk.’
local function add_callback_cache()
  if lfc_callback_cache_active then
    msg("Cache callback already active.", "debug")
  end
  msg("Adding cache callback.", "info")
  luatexbase.add_to_callback(
    "wrapup_run",
    function()
      if lfc_cache then
        msg("Updating cache ...", "log")
        write_cache()
      else
        msg("No cache data found!")
      end
    end,
    "lfc write cache to disk"
  )
  lfc_callback_cache_active = true
end
-- }}}

---@function add_callback_smcp() -- {{{
---@description Adds code into the luaotfload.patch_font callback.
---@description This adjusts font definition files as fonts are loaded and data
---@description   becomes available to avoid pre-loading unnecessarily.
local function add_callback_smcp()
  if lfc_callback_smcp_active then
    msg("Callback already active.", "debug")
  end
  msg("Adding smcp callback.", "info")
  luatexbase.add_to_callback(
    "luaotfload.patch_font",
    function(data, spec, id)
      local path = data.filename

      if lfc_cache.callbacks_smcp and lfc_cache.callbacks_smcp[path] then

        msg("Processing smcp callback ...", "info")
        msg({"Path:\t", path}, "debug")
        msg({"Spec:\t", spec}, "debug")
        msg({"Id:\t", id}, "debug")
        local fam = lfc_cache.callbacks_smcp[path].fam
        local incomplete = lfc_cache.incomplete 
        local fake_fd 
        if lfc_cache[fam] and lfc_cache[fam].fake_fd then 
          fake_fd = lfc_cache[fam].fake_fd end

        for line_no,_ in pairs(lfc_cache.callbacks_smcp[path]) do
          if line_no == "fam" or line_no == "related" then goto not_line_ref end

          if incomplete and incomplete[fam] and incomplete[fam][line_no] then

            msg({"Completing ", fam, "..."}, "log")

            msg_assert(fake_fd, "Data missing from cache!")
            msg({"line:\t", line_no}, "debug")

            if not data.resources.features.gsub or 
              not data.resources.features.gsub.smcp then
              fake_fd[line_no] = ""
              -- Warn because the usual LaTeX warning gets eaten.
              msg("Missing small-caps (italic/oblique/upright).")
            end
            msg({"fake_fd[line_no]:\t", line_no, ": ", 
              (fake_fd[line_no] == "" and "" or serialize(fake_fd[line_no]))},
              "debug")

            -- tidy up incompletes list
            incomplete[fam][line_no] = nil
            if count(incomplete[fam]) == 0 then 
              incomplete[fam] = nil 
              lfc_cache[fam].complete = true
            end
          end

          lfc_cache.callbacks_smcp[path][line_no] = nil

          :: not_line_ref ::
        end
        
        -- tidy up callbacks
        local cnt = count(lfc_cache.callbacks_smcp[path])
        if cnt == 1 and lfc_cache.callbacks_smcp[path].fam then 
          lfc_cache.callbacks_smcp[path] = nil 
        -- Cannot rely on symlink-type effect here because refs get resolved 
        --    when saving to disk.
        -- How does the loader manage this?
        -- What I'd like is to save and restore a pointer to the array (or
        --    whatever a table is, which I still have no idea what it is).
        elseif cnt == 2 and lfc_cache.callbacks_smcp[path].fam and 
          lfc_cache.callbacks_smcp[path].related then
          for _,rel_path in ipairs(lfc_cache.callbacks_smcp[path].related) do
            lfc_cache.callbacks_smcp[rel_path] = nil
          end
          lfc_cache.callbacks_smcp[path] = nil
        end

        msg({"Rewrote fd for ", fam, "..."}, "log")
        msg_debug("fake_fd:", "callback", fake_fd)

        msg("Checking cache enabled ...", "info")
        if not lfc_callback_cache_active then
          add_callback_cache()
        end
      end
    end,
    "lfc check for +smcp"
  )
  lfc_callback_smcp_active = true
end
--}}}

---@function add_callback_data() {{{
---@description Adds code into the luaotfload.patch_font callback.
---@description This just gathers data as fonts become available
---@description   to avoid pre-loading unnecessarily.
local function add_callback_data()
  if lfc_callback_data_active then
    msg("Callback already active.", "debug")
  end
  msg("Adding data callback.", "info")
  luatexbase.add_to_callback(
    "luaotfload.patch_font",
    function(data, spec, id)
      local path = data.filename

      if not lfc_cache.resources[path] then

        msg("Processing data callback ...", "info")
        msg({"Path:\t", path}, "debug")
        msg({"Spec:\t", spec}, "debug")
        msg({"Id:\t", id}, "debug")

        lfc_cache.resources[path] = {}
        local cached = lfc_cache.resources[path]
        cached.features = cached.features or {}
        local fea = cached.features

        local rfea = data.resources.features
        
        fea.gsub = rfea.gsub and {} or nil
        if fea.gsub then
          for _,i in ipairs({"tnum", "lnum", "onum", "pnum", "smcp", "subs",
            "sups"}) do
            fea.gsub[i] = rfea.gsub[i] and true or false
          end
        else
          fea.gsub = false
        end

        msg({"Cached resources for ", path, " ..."}, "log")
        msg_debug("Resources: ", "cache", lfc_cache.resources[path])

        msg("Checking cache is active ...", "info")
        if not lfc_callback_cache_active then
          add_callback_cache()
        end

      end

    end,
    "lfc cache font resources"
  )
  lfc_callback_data_active = true

end
--}}}

-- }}}

-------------------------------------------------------------------------------
-- babel
-- locale_lookup()    add_callback_babel()
-------------------------------------------------------------------------------
--- {{{

---@function locale_lookup(id) {{{
---@param   id    <int>  babel locale id
local function locale_lookup(id)
  msg_assert(Babel.locale_props, "Locale switching requires babel's onchar=ids!", "err")
  -- Lookup id in Babel.locale_props.
  local locale = Babel.locale_props[id] or nil
  if locale then
    -- Get name.
    local name = locale.name
    -- Lookup name in lfc_locales.
    locale = locale.name and lfc_locales[name] or nil
  end
  -- Setup for direct access subsequently.
  -- Add direct reference to lfc_locales.
  lfc_locales[id] = locale
  -- Return lfc_locales[name].
  return locale
end
-- }}}

---@function add_callback_babel() {{{
---@description This enables automatic font switching on locale changes.
---@description Requires babel's onchar=ids feature to get the locale.
local function lookup_fontid(locale, nfss_id)
  local nfss_hash = lfc_locales.nfss_attr_id2hash[nfss_id]
  local hash_to_fontid = locale.hash_to_fontid
  if not hash_to_fontid then
    return -1, nfss_hash
  end
  local fontid = hash_to_fontid[nfss_hash]
  if fontid then
    return fontid, nfss_hash
  end
  -- Second arg to splitat means keep splitting.
  local spec = nfss_hash and lpeg_match(Ct(splitat(p_colon,false)), nfss_hash)
    -- Disjunct shouldn't ever be needed, but just in case.
    or {"rm", "m", "n", "10"}
  if spec[2] == "mddefault" then
    spec[2] = (locale[spec[1]] and locale[spec[1]].mdseries) and
      locale[spec[1]].mdseries or "m"
  elseif spec[2] == "bfdefault" then
    spec[2] = (locale[spec[1]] and locale[spec[1]].bfseries) and
      locale[spec[1]].bfseries or "b"
  end
  local nfss_hash_adj = concat(spec, ":")
  fontid = hash_to_fontid[nfss_hash_adj]
  if fontid then
    hash_to_fontid[nfss_hash] = fontid
    return fontid, nfss_hash_adj
  end
  return fontid or -1, nfss_hash
end

local function add_callback_babel()

  if lfc_callback_babel_active then
    msg("Babel callback already active.", "debug")
  end

  local attr_locale = Babel and Babel.attr_locale or nil

  msg_assert(attr_locale, "Auto-switching fonts on locale changes requires \z
    babel's onchar=ids!", "err")

  local attr_nfss = lfc_locales.attr_nfss or nil

  msg_assert(attr_nfss, "No NFSS node attribute!", "bug")

  msg("Adding babel callbacks.", "info")

  luatexbase.add_to_callback(
    -- Max Chernoff https://chat.stackexchange.com/transcript/message/69340230#69340230
    --    ‘“if I change the font in the pre_linebreak_filter”
    --      Don't do that; use pre_shaping_filter instead.
    --      (Which is almost the same thing, except it covers \hbox in the
    --      output routine and won't break with complex scripts)’
    "pre_shaping_filter",
    function(head, groupcode, direction)
      local id_glyph = node.id("glyph")
      local id_hlist = node.id("hlist")
      local curr_locale_id, curr_nfss_id, curr_locale, nfss_hash
      local old_locale_id, old_nfss_id, curr_fontid = -1, -1, -1
      local name2fontid = lfc_locales.font_name2id
      local function do_nodes(node)
        while node do
          if node.id == id_glyph then
            curr_locale_id = nil
            curr_nfss_id = nil
            if node.attr then
              local att = node.attr.next
              while att do
                if att.number == attr_locale then
                  curr_locale_id = att.value
                elseif att.number == attr_nfss then
                  curr_nfss_id = att.value
                end
                if curr_nfss_id and curr_locale_id then
                  break
                else
                  att = att.next
                end
              end
            end

            if curr_locale_id ~= old_locale_id or curr_nfss_id ~= old_nfss_id
              then
              -- Get fontid here.
              local curr_locale = lfc_locales[curr_locale_id]
              curr_fontid = -1
              if curr_locale then
                nfss_hash = lfc_locales.nfss_attr_id2hash[curr_nfss_id]
                msg_assert(nfss_hash, {"No nfss_hash found for nfss_id ",
                  curr_nfss_id, "!"}, "warn")
                curr_fontid = nfss_hash and
                  curr_locale.hash_to_fontid[nfss_hash] or nil
                if not curr_fontid then
                  local spec = lfc_locales.curr_nfss or
                    {"rm", "mddefault", "m", "n"}
                  local fam = curr_locale[spec[1]] and
                    curr_locale[spec[1]].nfss_fam or nil
                  if fam then
                    local series = spec[2] == "mddefault" and
                      curr_locale[spec[1]].mdseries or (spec[2] == "bfdefault"
                      and curr_locale[spec[1]].bfseries or spec[2])
                    local shape, size = spec[3], spec[4]
                    local name = concat({"TU", fam, series, shape, size}, "/")
                    curr_fontid = name2fontid[name]
                    msg(concat({"callback pre_shaping_filter for babel auto-switch: \z
                      name: ", name, " fontid: ", curr_fontid}), "debug")
                  end
                end
              end
            end

            -- Cf. fontids and/or switch if required.
            if curr_fontid ~= -1 then 
              msg(concat({"callback pre_shaping_filter for babel auto-switch: \z
                setting current node to fontid ", curr_fontid}), "debug")
              node.font = curr_fontid
            end
          elseif node.id == id_hlist then
            do_nodes(node.list)
          end
          old_locale_id = curr_locale_id
          old_nfss_id = curr_nfss_id
          node = node.next
        end
      end
      do_nodes(head)
      return true
    end,
    "lfc auto-switch font on locale change"
  )

  -- msg("Adding babel font callback.", "info")
  -- luatexbase.add_to_callback(
  --   "luaotfload.patch_font",
  --   function(data, spec, id)
  --     msg("Processing babel font callback ...", "info")
  --     lfc_locales.font_name2id[spec] = id
  --   end,
  --   "lfc babel font callback"
  -- )

  lfc_callback_babel_active = true
end
-- }}}

-- }}}

-------------------------------------------------------------------------------
-- Callback functions **must** come before write_fake_fd()!!
--    Or, for some reason, one works and one doesn't.
--    I have no idea why ...
-- write_fake_fd() should be the **only** function calling add_callback_*().
--    All other functions may write requests to lfc_cache **only**.
-- This function is nonetheless called too often.
-- E.g. it defines *all* family matches for lookups, even though only some
--    are likely required.
-- write_fake_fd()  file_subs_empty() add_fake_fd() use_cached_fd()
-------------------------------------------------------------------------------
--- {{{

---@function write_fake_fd(fam, fake_fd, fake_fd_cfg) {{{
---@param fam:            <string>  NFSS family
---@param fake_fd:        <table>   If not cached
---@param fake_fd_cfg:    <table>   Configuration details
---         fea           = <string>  Features
---         scale_factor  = <number>  Scaling factor
---         suffix        = <string>  Suffix for NFSS family
---         cfg_scoped    = <table>   Special feature configs (if required)
---         loadsettings  = <string>  Special feature configs (if required)
---@description fake_fd should not be nil unless something has gone wrong.
---@description This should never happen in the automated case.
-- Cache format: see above
local function write_fake_fd(fam, fake_fd, fake_fd_cfg)
  local fea, scale_factor, suffix, cfg_scoped, loadsettings
    = fake_fd_cfg.fea,
      fake_fd_cfg.scale or nil,
      fake_fd_cfg.suffix or nil, 
      fake_fd_cfg.cfg_scoped or nil,
      fake_fd_cfg.loadsettings or ""

  msg({"Emulating font definition file for NFSS family ", fam, " with ",
    fea, " scaled ", scale_factor or "1", " suffixed ", suffix or "[none]",
    " loadsettings ", loadsettings or "[none]",
    cfg_scoped and " with special configs." or "."}, "log")


  -- Note this **DEPENDS** on b preceding o when sorted ....
  local fake_lookup = {
    ["fakebold"]    = {"b","*", function(curr, val) 
      return concat({curr, "embolden=", val, ";"}) end},
    ["fakeoblique"] = {"*","sl", function(curr, val) 
      return concat({curr, "slant=", val, ";"}) end},
  }
  if cfg_scoped and cfg_scoped.fake then
    local t = {}
    for no,line in ipairs(fake_fd) do
      if line ~= "" then
        t[line[1]] = t[line[1]] or {}
        t[line[1]][line[2]] = no
      end
    end
    for fake,value in sortedpairs(cfg_scoped.fake) do
      -- t must be updated when changes are made to ensure that e.g. bold oblique is faked.
      local lookup = fake_lookup[fake]
      if lookup then
        if lookup[1] ~= "*" and not t[lookup[1]] then
          local newlines = t.m and t.m or (t.k and t.k or (t.f and t.f or nil))
          if newlines then
            t[lookup[1]] = {}
            for shape,newline in pairs(newlines) do
              local l = fastcopy(fake_fd[newline])
              local base = l[1]
              l[1] = lookup[1]
              if l.ssub and l.ssub[1] == base then
                l.ssub[1] = lookup[1]
              end
              insert(fake_fd, l)
              t[lookup[1]][shape] = #fake_fd
            end
            local hash = format("%s:%s", lookup[1], lookup[2])
            cfg_scoped[hash] = cfg_scoped[hash] or {}
            cfg_scoped[hash].fea = lookup[3](cfg_scoped[hash].fea or "", value)
          else
            msg({"Sorry, but I cannot make ", fake, " as I can't find a base series."})
          end
        elseif lookup[2] ~= "*" then
          for series,shapes in pairs(t) do
            local no
            if shapes[lookup[2]] then
              local l = fake_fd[shapes[lookup[2]]]
              if l.ssub then
                no = shapes[lookup[2]]
              end
            elseif not shapes[lookup[2]] then
              no = #fake_fd + 1
            end
            if no then
              if shapes.n then
                local l = fastcopy(fake_fd[shapes.n])
                l[2] = lookup[2]
                fake_fd[no] = l
                local hash = format("%s:%s", series, lookup[2])
                cfg_scoped[hash] = cfg_scoped[hash] or {}
                cfg_scoped[hash].fea = lookup[3](cfg_scoped[hash].fea or "", value)
                t[series][lookup[2]] = no
              else
                msg({"Sorry, but I cannot make ", fake, " without a base shape."})
              end
            end
          end
        end
      else
        msg({"Sorry. I do not know how to make ", fake, "."})
      end
    end
  end

  local use_name = suffix and format("%s%s", fam, suffix) or fam
  local pre = {fastcopy(toks_enc_tu), embrace(use_name)}
  local out = {
    tok_declare_fam, fastcopy(pre), 
    loadsettings and embrace(loadsettings) or toks_empty_n
  }
  insert(pre, 1, tok_declare_shape)

  local onesize = str_onesize
  if scale_factor then
    if lfc_cache[fam].scalable then
      msg({"Scaling ", use_name, " to ", scale_factor, "."}, "info")
      onesize = concat({onesize, "s*[", scale_factor, "]"})
    else
      msg("Ignoring scaling factor for fonts with optical sizes.")
    end
  end

  local typeset_mode = lfc_cache[fam].typeset_mode or 0

  for _,line in ipairs(fake_fd) do
    if line ~= "" then 
      msg({"Preparing line: ", use_name, ": ", fea, " ", onesize}, "debug")
      local fea = fea
      if cfg_scoped then
        local scope_hash_series = concat({line[1], ":*"})
        local scope_hash_shape = concat({"*:", line[2]})
        local scope_hash = concat({line[1], line[2]}, ":")
        for _,h in ipairs({scope_hash_series, scope_hash_shape, scope_hash}) do
          if cfg_scoped[h] then
            local cfg = cfg_scoped[h]
            fea = cfg.fea and concat({fea or "", cfg.fea}) or fea
          end 
        end
      end
      msg_debug("Concatenated fea: ", "defn", fea)
      msg_debug(" ... for line: ", "defn", line)
      append(out, write_declare_shape(use_name, pre, line, toks_empty_n, fea, 
        onesize))
    end
  end

  -- Requires lua-unicode-math.
  -- No suffix for maths, so fam is OK here.
  if typeset_mode == 1 and not find(fam, "%-sf$") and not find (fam, "%-ssf$") then
    append(out, {tok_declare_m_scr_map, toks_enc_tu, embrace(fam),
      toks_enc_tu, embrace(format("%s-sf", fam)), toks_enc_tu, embrace(format("%s-ssf", fam))})
  end

  msg_debug("Out (partially tokenized): ", "defn", out)
  out = flattened({out})
  msg_debug("Out (streamed): ", "defn", out)
  sprint(-2,out)

  if typeset_mode == 0 then

    -- text may be incomplete

    if not lfc_cache[fam].complete and not lfc_callback_smcp_active then
      add_callback_smcp()
    end

    msg_assert(lfc_cache[fam].paths, {"No paths cached for ", fam, "!"}, "debug")

    if not lfc_callback_data_active then
      for _,path in ipairs(lfc_cache[fam].paths) do
        if not lfc_cache.resources[path] then
          add_callback_data()
          break
        end
      end
    end

  end
end
-- }}}

---@function function file_subs_empty(filename) {{{
---@param       <string> filename (with any extension; no path)
---@description Substitutes the `.tex` file for <filename> using the LaTeX fn.
local function file_subs_empty(filename)
  return sprint(-2, flattened({tok_file_subs, embrace(filename), 
    toks_file_empty}))
end
-- }}}

---@function add_fake_fd(fam, fake_fd, fake_fd_cfg) {{{
---@see         write_fake_fd()
---@description A wrapper around write_fake_fd() which avoids defining fonts
---@description   unnecessarily (and so avoids unnecessary callbacks etc.).
local function add_fake_fd(fam, fake_fd, fake_fd_cfg)
  local suffix = fake_fd_cfg.suffix or nil
  local fd_filename = suffix and format("tu%s%s.fd", fam, suffix) or format("tu%s.fd", fam)
  local fn = format("__lfc_%s", fd_filename)
  luafunction_to_cs(fn, function ()
    return write_fake_fd(fam, fake_fd, fake_fd_cfg)
  end, "global", "protected")
  fn = create(fn)
  file_subs_empty(fd_filename)
  sprint(-2, flattened({tok_hook_gput_code, tok_group_begin, 
    hook_file_before(fd_filename), tok_group_end, toks_dot, embrace(fn)}))
end
-- }}}

---@function use_cached_fd(fam, fake_fd_cfg, now) {{{
---@param fam         <string>    Name of a cached meta-family.
---@param fake_fd_cfg <table>     See write_fake_fd()
---@param now         <boolean>   Whether to write defns or setup hook.
local function use_cached_fd(fam, fake_fd_cfg, now) 
  msg_assert(lfc_cache[fam] and lfc_cache[fam].fake_fd,
    "Cache failure. Try removing the cache before recompiling.")
  msg({"Using cached fd emulation for ", fam, "."}, "debug")

  msg_debug("Cached fd:\n", "cache", lfc_cache[fam].fake_fd)
  if now then
    return write_fake_fd(fam, lfc_cache[fam].fake_fd, fake_fd_cfg) 
  else
    return add_fake_fd(fam, lfc_cache[fam].fake_fd, fake_fd_cfg) 
  end
end
-- }}}

--- }}}

-------------------------------------------------------------------------------
-- Main configuration function & auxiliaries 
-- font_config_aux_sel()  font_config_aux()  font_config()
-------------------------------------------------------------------------------
---@function font_config_aux_sel(fam, config, property, fallback) {{{
---@param   fam       <string>
---@param   config    <table>
---@param   property  <string>    e.g. "scale"
---@param   fallback  <anything>  e.g. 1
local function font_config_aux_sel(fam, config, property, fallback)
  return (config[fam] and config[fam][property] and config[fam][property]) or
    (config[property] and config[property]) or fallback
end
-- }}}
---@function font_config_aux(fam, config, typeset_mode) {{{
---@param   fam           <string>  family name
---@param   config        <table>   overall config passed/created/modified 
---                                   to/by font_config()
---@param   typeset_mode  <int>     0 (text) or 1 (math)
---@description Returns keyed table and boolean or nil:
---@description   fea   configured features (string),
---@description   scale (number) or nil, 
---@description   suffix (string) or nil
---@description   cfg_scoped (table) or nil
---@description   loadsettings (string) or ""
---@description The table may be passed more-or-less as-is to the writing 
---@description   functions.
local function font_config_aux(fam, config, typeset_mode)

  -- local fea = font_config_aux_sel(fam, config, "fea", nil)

  local maths = (font_config_aux_sel(fam, config, "default", nil)
    and typeset_mode == 0) and font_config_aux_sel(fam, config, "maths", nil)
    or nil
  -- local fea_base =
  --   maths and font_config_aux_sel(fam, config, "fea_base", nil) or nil

  -- local suffix = font_config_aux_sel(fam, config, "suffix", nil) 
  -- local suffix_base =
  --   maths and font_config_aux_sel(fam, config, "suffix_base", "-base") or nil

  -- if fea then 
  --   if maths then
  --     fea_base, suffix_base = parse_fea(fea, 2)
  --   end
  --   fea, suffix = parse_fea(fea, typeset_mode) 
  -- else 
  --   if maths then
  --     fea_base = str_fea_base_default
  --     suffix_base = "-base"
  --   end
  --   fea = typeset_mode == 0 and str_fea_default or str_fea_math_default
  -- end
  -- msg_assert(fea ~= nil, "fea should never be nil!")

  -- local cfg_scoped = font_config_aux_sel(fam, config, "cfg_scoped", nil)
  -- if cfg_scoped then
  --   for this,cfg_scope in ipairs(cfg_scoped) do
  --     if not cfg_scope.fea then
  --       -- cfg_scope.fea, _ = parse_fea(cfg_scope.fea, typeset_mode)
  --     -- else
  --       -- Discard do-nothing entries.
  --       cfg_scoped[this] = nil
  --     end
  --   end
  -- end

  return {
    cfg_scoped = font_config_aux_sel(fam, config, "cfg_scoped", nil),
    fea = font_config_aux_sel(fam, config, "fea", nil), 
    fea_base = maths and font_config_aux_sel(fam, config, "fea_base", nil)
      or nil,
    loadsettings = font_config_aux_sel(fam, config, "loadsettings", ""),
    scale = font_config_aux_sel(fam, config, "scale", nil),
    suffix = font_config_aux_sel(fam, config, "suffix", nil),
    suffix_base = maths and font_config_aux_sel(fam, config, "suffix_base",
      "-base") or nil,
  }, maths
end
-- }}}

---@function font_config(targ, config[, immediate]) -- {{{
---@param target    required <string>   Font specification to resolve.
---@param config    optional <table>    Configuration details.
---@param immediate optional <boolean>  Whether to write defns or setup hook.
---@description Main function: configures NFSS families on-the-fly, similar to
---@description   fontspec.
---@description Takes a font request and configuration, possibly writes one or 
---@description   more font definition files and returns table of data.
-- Should be broken up?!
local function font_config(targ, config, immediate)

  if targ == nil then return nil end

  targ = lower(targ)
  if not immediate and (config == "true" or config == "false") then
    immediate = config
    config = nil
  end
  config = config or {}
  immediate = immediate or false

  local scale = config.scale
  
  local f = get_font_data(targ, config.force or false)

  if f == nil or f.metadata == nil then return nil end
  local metadata = f.metadata

  local fam_meta = metadata.fam_meta
  msg_assert(fam_meta ~= nil, {"No reults for ", targ})
  local meta_suffix --, meta_suffix_base, fam_meta_base

  if not metadata.cached then 

    local data = f.data
    if data == nil then return nil end

    local parsed_fam

    local nfss_hashes = {}
    local regular = false
    local book = false
    local medium = false


    -- Adjust returned data for compatibility with NFSS
    --    - Reduce width + weight -> series
    --    - Reduce style + variant -> shape
    for name,font in pairs(data) do
      msg_debug("font_config() :: NFSSify " .. name, "data", font)

      local fullname = font.fullname
      -- text: 0 ; maths: 1; other: 2
      local typeset_mode = 0
      
      -- Best would be to check for the MATH table, but we don't want to
      --    load every font for that, so do this for now.
      if find(fullname, "math") and not (find(fullname, "mathematica") 
        or find(fullname, "cyrillic")) then typeset_mode = 1 end

      local width = font.width
      local weight = font.weight
      local fontweight = font.fontweight
      local style = font.style
      local variant = font.variant
      -- family is more specific than familyname
      local family = font.familyname

      local series, shape

      if fam_meta ~= family then

        family = (gsub(family, variant, ""))
        if not (find(fam_meta, "%d")) then
          family = (gsub(family, "%d", ""))
        end
        family = (gsub(family, style, ""))
        family = (gsub(family, weight, ""))
        if fontweight then family = (gsub(family, fontweight, "")) end
        family = (gsub(family, width, ""))

        if style == "oblique" or style == "slanted" then
          family = (gsub((gsub(family, "oblique", "")), "slanted", ""))
        end

        if variant == "smallcaps" then
          family = (gsub(family, "caps", ""))
          family = (gsub(family, "sc", ""))
        end

        -- For latin modern roman unslanted, which claims to be perfectly ‘normal’
        if (find(family, "unslanted")) then
          msg_debug("Found \'unslanted\' in family name.", "data", family)

          family = (gsub(family, "unslanted", ""))
          if (style == "normal" or style == "regular") and variant == "normal" then
            style = "uprightitalic"
          end

          msg({name, ": family -> ", family, "; style -> ", style, "."}, "debug")

        end

      end

      parsed_fam = parsed_fam or {}
      parsed_fam[family] = parsed_fam[family] or {}
      local t = parsed_fam[family]

      if weight == "normal" then
        if fontweight then
          if fontweight == "regular" then
            regular = true
            weight = fontweight
          elseif fontweight == "book" then 
            book = true
            weight = fontweight
          elseif  fontweight == "medium" then 
            medium = true
            weight = fontweight
          end
        end
      end

      -- translate to NFSS identifiers (texdoc fntguide)
      local nfss_weight   = parse_spec(weights, weight)
      local nfss_width    = parse_spec(widths, width)
      local nfss_style    = parse_spec(styles, style)
      local nfss_variant  = parse_spec(variants, variant)

      series  = parse_nfss(nfss_weight, nfss_width, "m")
      shape   = parse_nfss(nfss_variant, nfss_style, "n")

      -- Hash is <family>:<series>:<shape>[<minsize>:<maxsize>]
      local nfss_hash = format("%s:%s:%s%s%s", family, series, shape, 
        font.minsize ~= nil and format(":%s", font.minsize) or "", 
        font.maxsize ~= nil and format(":%s", font.maxsize) or "")

      font.series = series
      font.shape = shape
      font.nfss_hash = nfss_hash
      font.nfss_family = family
      font.typeset_mode = typeset_mode
      
      nfss_hashes[family] = nfss_hashes[family] or {}
      nfss_hashes[family][nfss_hash] = nfss_hashes[family][nfss_hash] or 0
      nfss_hashes[family][nfss_hash] = nfss_hashes[family][nfss_hash] + 1

      t[series] = t[series] or {}
      t[series][shape] = t[series][shape] or {}

      insert(t[series][shape], font)

    end

    if parsed_fam == nil then --and parsed_fam_oldstyle == nil then 
      return nil 
    end

    -- What to do about the common weights NFSS doesn't cover?
    -- e.g. ‘medium’ and ‘book’ often differ from both ‘regular’ and each other
    -- But treating them as distinct families still seems wrong.
    -- They should be installed as weights, but this is tricky as it breaks
    --  font selections unless additional change rules are provided.
    -- Normally these are made into different families, but then you must 
    --  either assign other weights arbitrarily to those families or duplicate
    --  entries in multiple fds & neither is really good to do on-the-fly.

    -- So what to do here?
    -- (6) 1. book    :-> k (non-standard)
    --        medium  :-> f (arbitrary)
    --        regular :-> m
    --     2. ~(\exists x) (m = x) --> ((\exists x} (k = x) --> (k :-> m))
    --     3. ~(\exists x) (m = x) --> ((\exists x} (f = x) --> (f :-> m))

    -- Nowadays so many fonts distinguish these ...
    
    for fam,data in pairs(parsed_fam) do
      if not data.m then
        if data.k then
          data.m = data.k
          data.k = nil
        elseif data.f then
          data.m = data.f
          data.f = nil
        end
      end
    end

    -- link families to fam_meta

    lfc_cache.meta_families.by_meta_fam[fam_meta] = {}
    local by_meta_fam = lfc_cache.meta_families.by_meta_fam[fam_meta]


    -- sortedpairs() for consistent regression tests.
    for fam,fam_data in sortedpairs(parsed_fam) do

      local typeset_mode
      for series,shapes in pairs(fam_data) do
        for shape,fnts in pairs(shapes) do
          typeset_mode = fnts[1].typeset_mode
          break
        end
      end

      local fam_sf, fam_ssf, by_meta_math
      if typeset_mode == 1 then 
        fam_sf, fam_ssf = format("%s-sf", fam), format("%s-ssf", fam) 
      end

      local fake_fd, fake_fd_sf, fake_fd_ssf
      -- Obviously, this is a stupid way to do this ....
      -- Probably better to get the data back from the cache or return a
      --    keyed table?
      local f1, f2, f3 = prepare_fake_fd(fam, fam_data, typeset_mode)
      if not f2 then fake_fd = f1
      else
        for _,fd in ipairs({f1,f2,f3}) do
          for _,line in ipairs(fd) do
            local fs = line[5] or line[4]
            if not fs then goto maybe end
            if fs == "" then fake_fd = fd
            elseif find(fs, str_fea_math_sf) then fake_fd_sf = fd
            elseif find(fs, str_fea_math_ssf) then fake_fd_ssf = fd
            end
            break
            :: maybe ::
          end
        end
        msg_assert(fake_fd and fake_fd_sf and fake_fd_ssf, "Mismatching maths \z
          families!")
      end

      if fake_fd then
        insert(by_meta_fam, fam)

        if typeset_mode == 1 then 
          msg_assert(fake_fd_sf and fake_fd_ssf, 
            "Missing script and scriptscript!")
          lfc_cache.meta_families.by_meta_math[fam] = {
            fam, fam_sf, fam_ssf
          }
        end


        local fake_fd_cfg, math_alpha = 
          font_config_aux(fam, config, typeset_mode)

        if immediate then

          write_fake_fd(fam, fake_fd, fake_fd_cfg) 

          if fake_fd_sf then 
            write_fake_fd(fam_sf, fake_fd_sf, fake_fd_cfg) 
          end
          if fake_fd_ssf then 
            write_fake_fd(fam_ssf, fake_fd_ssf, fake_fd_cfg)
          end
        else
          add_fake_fd(fam, fake_fd, fake_fd_cfg)

          if fake_fd_sf then 
            add_fake_fd(fam_sf, fake_fd_sf, fake_fd_cfg)
          end
          if fake_fd_ssf then 
            add_fake_fd(fam_ssf, fake_fd_ssf, fake_fd_cfg)
          end
        end

        -- If needed -base for non-math fonts is never immediate.
        if math_alpha then
          local fake_fd_base_cfg = fastcopy(fake_fd_cfg)
          fake_fd_base_cfg.fea = fake_fd_base_cfg.fea_base
          fake_fd_base_cfg.suffix = fake_fd_base_cfg.suffix_base
          -- TODO Should this use specified features?
          -- fake_fd_base_cfg.fea = str_fea_base_default
          -- fake_fd_base_cfg.suffix = "-base"
          add_fake_fd(fam, fake_fd, fake_fd_base_cfg)
          -- fam_meta_base = format("%s%s", fam_meta, fake_fd_base_cfg.suffix_base)
        end


        -- Need a different way to handle this.
        -- It shouldn't be disconnected this way.
        if fake_fd_cfg.suffix and fam_meta == fam then 
          meta_suffix = fake_fd_cfg.suffix
          -- meta_suffix_base = fake_fd_cfg.suffix_base or nil
        end
      end

    end

    if not lfc_callback_cache_active then add_callback_cache() end

  else

    -- TODO this prepares **way** too many families!!

    local by_meta_fam = lfc_cache.meta_families.by_meta_fam[fam_meta]
    local all_math = false
    if not by_meta_fam then
      by_meta_fam = lfc_cache.meta_families.by_meta_math[fam_meta]
      all_math = true
    end

    if not all_math then
      for _,fam in ipairs(by_meta_fam) do

        local typeset_mode = lfc_cache[fam].typeset_mode

        local fake_fd_cfg, math_alpha = 
          font_config_aux(fam, config, typeset_mode)

        if typeset_mode == 0 then

          use_cached_fd(fam, fake_fd_cfg, immediate) 

          -- If needed -base for non-math fonts is never immediate.
          if math_alpha then
            local fake_fd_base_cfg = fastcopy(fake_fd_cfg)
            fake_fd_base_cfg.fea = fake_fd_base_cfg.fea_base
            fake_fd_base_cfg.suffix = fake_fd_base_cfg.suffix_base
            -- TODO Should this use specified features?
            -- fake_fd_base_cfg.fea = str_fea_base_default
            -- fake_fd_base_cfg.suffix = "-base"
            use_cached_fd(fam, fake_fd_base_cfg, false)
            -- fam_meta_base = format("%s%s", fam_meta, fake_fd_base_cfg.suffix_base)
          end

        else
          -- Pick up the additional maths fds.
          local meta_math = lfc_cache.meta_families.by_meta_math[fam]
          msg_assert(meta_math, "Missing meta math from cache!")
          for _,mfam in ipairs(meta_math) do
            use_cached_fd(mfam, fake_fd_cfg, immediate) 
          end
        end

        -- Need a different way to handle this.
        -- It shouldn't be disconnected this way.
        if fake_fd_cfg.suffix and fam_meta == fam then
          meta_suffix = fake_fd_cfg.suffix
          -- meta_suffix_base = fake_fd_cfg.suffix_base
        end
      end

    else
      for _,mfam in ipairs(by_meta_fam) do

        local fake_fd_cfg = font_config_aux(mfam, config, 1)
        use_cached_fd(mfam, fake_fd_cfg, immediate)

        if fake_fd_cfg.suffix and fam_meta == mfam then
          meta_suffix = fake_fd_cfg.suffix
        end

      end
    end

  end

  local fam_meta_root = fam_meta
  if meta_suffix then fam_meta = format("%s%s", fam_meta, meta_suffix) end
  return fam_meta, fam_meta_root
end
-- }}}


-------------------------------------------------------------------------------
-- Ephemeral data structure
-- Note that the concept of meta family here is distinct from the one used
--    in font_config() etc.
-- A font_set consists of 4+ families: rm, sf, tt, math.
-- A doc_family consists of a 3-place sequence: {NFSS name, normal, bold} 
--    where normal and bold are the relevant NFSS series.
-------------------------------------------------------------------------------
-- Tables (font sets aka font sets) {{{
local font_sets     = {
  __curr    = "default",
  __known   = {
    default = {
      nfss_default_families   = {},
      nfss_doc_families       = {},
    },
  },
}
font_sets.__new   = function(name) 
  local known = font_sets.__known
  msg_assert(not find(name, "^__") and name ~= "default" and 
    name ~= "nfss_default_families" and name ~= "nfss_doc_families", 
    concat({"Font set \'", name, "\' not permitted!"}), "err")
  msg_assert(not known[name], concat({"Font set \'", name,
    "\' already defined!"}), "err")
  known[name] = {
    nfss_default_families   = {},
    nfss_doc_families       = {},
  }
  return known[name] 
end
font_sets.__copy  = function(base,name) 
  local known = font_sets.__known
  local new = font_sets.__new(name)
  msg_assert(known[base], concat({"Font set \'", base, "\' unknown!"}), "err")
  msg_assert(known[base].nfss_doc_families and known[base].nfss_default_families,
    concat({"Font set \'", base, "\' not setup properly!"}), "bug")
  for i,j in sortedpairs(known[base].nfss_default_families) do
    known[name].nfss_default_families[i] = j
  end
  for i,j in sortedpairs(known[base].nfss_doc_families) do
    if j.default then
      known[name].nfss_doc_families[i] = j
    end
  end
  return known[name] 
end
do
  local mt  = {
    __index     = function(t, key) 
      local curr = t.__curr
      local known = t.__known
      if key == "nfss_default_families" or key == "nfss_doc_families" then
        return known[curr][key]
      else
        msg_assert(known[key], concat({"Current font set \'", key, 
        "\' does not exist!"}), "err")
        return known[key]
      end
    end,
    __newindex    = function(t, key, value)
      msg({"Invalid attempt to access font set (key=\"", key,
        "\", value=\"", value, "\". If you don't think you did this or do \z
        not know what this means, please open an issue at \z
        https://codeberg.org/cfr/nfssext/issues."}, "err")
    end,
  }
  setmetatable(font_sets, mt)
end
local function get_curr_nfss_families()
  local curr = font_sets.__curr
  local known = font_sets.__known
  if known[curr] and known[curr].nfss_doc_families and 
    known[curr].nfss_default_families then
    return known[curr].nfss_doc_families, known[curr].nfss_default_families
  elseif not known[curr] then
    msg(concat({"Font set \'", curr, "\' not configured!"}), "err")
  else
    msg("No current font set!", "bug")
  end
end
local function new_font_set(name) 
  return font_sets.__new(name)
end
local function copy_font_set(base,name) 
  return font_sets.__copy(base,name)
end
-- }}}

-------------------------------------------------------------------------------
-- LaTeX interface things
-- do_with_<one|two|three>_scanner()
-- get_fam_default_scanner()            set_font_set()             
-- \__lfc_set_rm:n    \__lfc_set_sf:n   \__lfc_set_tt:n   \__lfc_set_math:n
-- \__lfc_set_fam_name:n                \__lfc_set_fam_cfg:nn
-- \__lfc_set_fam_scoped_fea:nn         \__lfc_set_fam_features:nnn
-- \__lfc_set_font_set:n                \__lfc_new_font_set:n
-- \__lfc_configure_doc_families:       \__lfc_new_font_set:nn
-- \__lfc_parse_spec:nn                 \__lfc_parse_nfss:nnn
-- \__lfc_babel_auto:n
-- tables: fam_defaults, fam_to_maths
-- \__lfc_set_log_level:n \__lfc_debug_set_true:  \__lfc_debug_set_false:
-- \__lfc_debug_set_cats_scanner:n
-------------------------------------------------------------------------------
--- {{{
-- Scanners for 1, 2, 3 or n arguments.
-- {{{
---@function do_with_one_scanner(fn) {{{
---@param fn    <function>  Function to execute on argument.
---@description Returns a function which picks up and does something with
---@description one TeX argument.
---@description An attempt to generalise get_fam_default_scanner() above.
local function do_with_one_scanner(fn)
  return function()
    local one = param(false)
    msg({"Scanned one: ", one}, "debug")
    return fn(one)
  end
end
-- }}}

---@function do_with_two_scanner(fn) {{{
---@param fn    <function>  Function to execute on arguments.
---@description Returns a function which picks up and does something with
---@description   two TeX arguments.
local function do_with_two_scanner(fn)
  return function()
    local one = param(false)
    local two = param(false)
    msg({"Scanned two: ", one, " | ", two}, "debug")
    return fn(one, two)
  end
end
-- }}}

---@function do_with_n_scanner(fn) {{{
---@param fn    <function>  Function to execute on arguments.
---@param n     <int>       No. of arguments.
---@description Returns a function which picks up and does something with
---@description   n TeX arguments.
local function do_with_n_scanner(fn, n)
  return function()
    local p = {}
    for i = 1, n do
      p[i]    = param(false)
    end
    msg({"Scanned three: ", concat(p, " | ")}, "debug")
    return fn(table.unpack(p))
  end
end
-- }}}
-- }}}

-- Lookup tables for default text families, text families in maths mode.
-- {{{
local fam_defaults = { -- {{{
  rm = tok_rmdefault,
  sf = tok_sfdefault,
  tt = tok_ttdefault,
}
-- }}}

local fam_to_maths = { -- {{{
  rm = tok_mathrm,
  sf = tok_mathsf,
  tt = tok_mathtt,
}
local fam_to_series = { -- {{{
  rm = {tok_mdseries_rm, tok_bfseries_rm},
  sf = {tok_mdseries_sf, tok_bfseries_sf},
  tt = {tok_mdseries_tt, tok_bfseries_tt},
}
-- }}}
-- }}}
-- }}}

local nfss_doc_families_cnt = 0

-- Scanner creators.
-- Scanners for additional and family names, a general one for features, and specifics one for scoped features and the features key-value interface.
-- {{{
---@function get_fam_default_scanner(fam) {{{
---@param fam   <string: "rm" | "sf" | "tt">  NFSS default family.
---@description Returns a Lua function which scans an argument and sets the
---@description   specified family default to the given value.
local function get_fam_default_scanner(fam) 
  return do_with_one_scanner(
    function(fam_name)
      local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
      if nfss_default_families[fam] then
        -- In case this is a copied font set  and we're overriding an existing
        --    family, drop it.
        nfss_doc_families[nfss_default_families[fam]] = nil
      end
      local cleanname = cleanfilename(fam_name)
      nfss_doc_families_cnt = nfss_doc_families_cnt + 1
      local t_name = concat({cleanname, nfss_doc_families_cnt}, "_")
      nfss_doc_families[t_name] = {
        name = tostring(fam_name),
        cleanname = cleanname,
        default = fam,
        t_name = t_name,
        suffixes = {},
      }
      if fam ~= "math" then
        nfss_doc_families[t_name].typeset_mode = 0
        nfss_doc_families[t_name].fea_list = fastcopy(list_fea_default)
        nfss_doc_families[t_name].fea_base_list = fastcopy(list_fea_base_default)
        nfss_doc_families[t_name].suffixes_base = {base = "true"}
      else
        nfss_doc_families[t_name].typeset_mode = 1
        nfss_doc_families[t_name].fea_list = fastcopy(list_fea_math_default)
      end
      nfss_default_families[fam] = nfss_doc_families[t_name]
      nfss_doc_families.curr = t_name
      msg_debug("NFSS default families: ", "doc", nfss_default_families)
    end)
end
-- }}}

-- tex \__lfc_set_fam_name:n {{{
---@description Returns a function which takes a name and stores it.
luafunction_to_cs("__lfc_set_fam_name:n", do_with_one_scanner(
  function(name)
    local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
    local cleanname = cleanfilename(name)
    nfss_doc_families_cnt = nfss_doc_families_cnt + 1
    local t_name = concat({cleanname, nfss_doc_families_cnt}, "_")
    nfss_doc_families[t_name] = {
      name = tostring(name),
      cleanname = cleanname,
      fea_list = fastcopy(list_fea_default),
      suffixes = {},
    }
    nfss_doc_families.curr = t_name
    msg_debug("NFSS doc families: ", "doc", nfss_doc_families)
  end)
)
-- }}}

---@function set_font_set(name) {{{
---@param       name    <string>
---@description Sets the current font set to name.
---@description   font set to that name.
local function set_font_set(name)
  name = name and tostring(name) or "default"
  font_sets.__curr = name
  msg_debug("lfc font sets: ", "doc", font_sets)
end
-- }}}

-- tex \__lfc_set_font_set:n {{{
---@description Returns a function which takes a name and sets the current
---@description   font set to that name.
luafunction_to_cs("__lfc_set_font_set:n", do_with_one_scanner(
  function(name)
    name = name and tostring(name) or "default"
    font_sets.__curr = name
    msg_debug("lfc font sets: ", "doc", font_sets)
  end)
)
-- }}}

-- tex \__lfc_new_font_set:n {{{
---@description Returns a function which takes a name and creates a
---@description   minimal font set of that name, if it
---@description   doesn't exist, or returns an error o/w. 
luafunction_to_cs("__lfc_new_font_set:n", do_with_one_scanner(
  function(name)
    if not name then return nil end
    new_font_set(tostring(name))
    msg_debug("lfc font sets: ", "doc", font_sets)
  end)
)
-- }}}

-- tex \__lfc_new_font_set:nn {{{
---@description Returns a function which takes two names and creates a
---@description   copies a font set of the first name to a new
---@description   font set of the second name.
luafunction_to_cs("__lfc_new_font_set:nn", do_with_two_scanner(
  function(base, name)
    if not base or not name then return nil end
    copy_font_set(tostring(base), tostring(name))
    msg_debug("lfc font sets: ", "doc", font_sets)
  end)
)
-- }}}

--- tex \__lfc_set_fam_cfg:nn
--- tex \__lfc_set_fam_scoped_fea:nn
--- tex \__lfc_set_fam_features:nnnn {{{
do
  local nums = {
    lnum  = "lf",
    onum  = "osf",
    pnum  = "prop",
    subs  = "subs",
    sups  = "sups",
    tnum  = "tab",
  }
  local merge = table.merge
  local tohash, fromhash, hashed = table.tohash, table.fromhash, table.hashed

  ---@function append_fea(fea_list, suffixes, fea, fea_base_list, suffixes_base)
  -- TODO Needs adjusting for scope!
  ---@function append_fea(fea, mode[, curr]) {{{
  ---@parameter   fea   <string>    fea spec to append
  ---@parameter   mode  <int>       typesetting mode 0 | 1 | 2
  ---@parameter   curr  <table>     current context (optional)
  ---@description curr is only required (or recommended?) when scope adjustment
  ---@description   is required.
  local function append_fea(fea, mode, curr)
    local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
    curr = curr or nfss_doc_families[nfss_doc_families.curr]
    local t_fea = type(fea) == "table" and fea or fea_split(fea)
    local fea_list, suffixes
    if mode < 2 then
      fea_list, suffixes = curr.fea_list, curr.suffixes
    else
      fea_list, suffixes = curr.fea_base_list, curr.suffixes_base
    end
    for key,val in sortedpairs(t_fea) do
      if key == "" or val == "nil" or key == "nil" then t_fea[key] = nil
      elseif (not fea_list[key]) or (fea_list[key] ~= val) then
        if val == "true" or val == "false" then
          fea_list[key] = val
          -- val = val == "true" and true or false
          if suffixes then suffixes[nums[key] and nums[key] or key] = val end
        elseif find(key, "^+cv%d%d$") or find(key, "^[+-]nalt$") or
          find(key, "^[+-]salt$") then
          local prefix  = lpeg_match(p_sign, key)
          local name    = lpeg_match(p_unsign, key)
          if type(val) ~= "table" then
            val = {[tonumber(val)] = prefix}
          else
            local t = {}
            for _,v in ipairs(val) do t[tonumber(v)] = prefix end
            val = t
          end
          if not fea_list[name] then
            fea_list[name] = val
          else 
            for no,valence in pairs(val) do
              fea_list[name][no] = valence
            end
          end
          if suffixes then
            suffixes[name] = fea_list[name] -- and fastcopy(fea_list[name]) or nil
          end
        elseif find(key, "^[+-]ss%d%d$") then
          local prefix  = lpeg_match(p_sign, key) == "+" and "true" or "false"
          local name    = lpeg_match(p_unsign, key)
          fea_list[name] = prefix
          if suffixes then suffixes[name] = prefix end
        else
          fea_list[key] = val
          if suffixes then suffixes[key] = val end
        end
      end
    end
  end
  -- }}}
  ---@function concat_fea(fea_list) {{{
  local function concat_fea(fea_list)
    local fea_t = {}
    for key,val in sortedpairs(fea_list) do
      if key == "nalt" or key == "salt" then
        for ind,valence in sortedpairs(val) do
          -- valence is ±; ind is numeric; key is nalt | salt
          insert(fea_t, format("%s%s=%02d", valence, key, ind))
        end
      elseif find(key, "^cv%d%d$") then
        for ind,valence in sortedpairs(val) do
          -- valence is ±; ind is numeric; key is cv%d%d
          insert(fea_t, format("%s%s=%d", valence, key, ind))
        end
      elseif find(key, "^ss%d%d$") then
        -- val is "true"/"false"
        msg_assert(val == "true" or val == "false", concat({"Expected value of ",
          key, " to be '\"true\"' or '\"false\"' but found ", val, "!"}), "bug")
        insert(fea_t, format("%s%s", val == "true" and "+" or "-", key))
      elseif type(val) == "string" then
        if val == "true" or val == "false" then
          insert(fea_t, format("%s%s", val == "true" and "+" or "-", key))
        else
          insert(fea_t, format("%s=%s", key, val))
        end
      end
    end
    return #fea_t > 0 and format("%s;", concat(fea_t, ";")) or ""
  end
  -- }}}
  ---@function concat_suffix(suffix_list, exclude) {{{
  local function concat_suffix(suffixes, exclude)
    exclude = exclude or {}
    if count(suffixes) == 0 then return "" end
    local suffix_t = {}
    for key,val in sortedpairs(suffixes) do
      if not exclude[key] or exclude[key] ~= val then
        if key == "nalt" or key == "salt" then
          for ind,valence in sortedpairs(val) do
            -- valence is ±; ind is numeric; key is nalt | salt
            insert(suffix_t, format("%s%s:%02d", valence, key, ind))
          end
        elseif  find(key, "^cv%d%d$") then
          for ind, valence in sortedpairs(val) do
            -- valence is ±; ind is numeric; key is cv%d%d
            insert(suffix_t, format("%s%s:%d", valence, key, ind))
          end
        elseif find(key, "^ss%d%d$") then
          -- val is "true"/"false"
          insert(suffix_t, format("%s%s", val == "true" and "+" or "-", key))
        elseif type(val) == "string" then
          if val == "true" or val == "false" then
            insert(suffix_t, format("%s%s", val == "true" and "" or "no", key))
          else
            insert(suffix_t, format("%s:%s", key, val))
          end
        -- elseif type(val) == "boolean" then
        --   insert(suffix_t, format("%s%s", val and "" or "no", key))
        end
      end
    end
    return #suffix_t > 0 and format("-%s", concat(suffix_t, "-")) or ""
  end
  -- }}}
  ---@table features_text_lookup {{{
  local features_text_lookup = {
    -- script    = {default = "dflt", latin = "ltn"},
    -- language  = {},
    alternates = {
      ["annotation"]        = function(val) 
        if type(val) ~= "table" then val = {val} end
        for i,v in ipairs(val) do
          val[i] = format("+nalt=%02d", tonumber(v) or 0)
        end
        return concat(val, ";")
        -- return format("+nalt=%d", tonumber(val) or 0)
        -- if type(val) == "string" then val = {val} end
        -- for i,v in ipairs(val) do
        --   val[i] = format("%02d", tonumber(val))
        -- end
        -- return {["+nalt"] = val}
        -- return {["+nalt"] = format("%02d", tonumber(val))}
        -- return helper("nalt", val)
      --   local ret = {nalt = {}}
      --   if type(val) == "string" then
      --     ret.nalt[val] = "+"
      --   else 
      --     for _,v in ipairs(val) do 
      --       ret.nalt[val] = "+"
      --     end
      --   end
      --   return ret
      end,
      ["charactervariant"]  = function(val) 
        if type(val) == "string" then val = {val} end
        for i,v in ipairs(val) do
          local t = lpeg_match(Ct(splitat(p_colon,true)), v)
          val[i] = format("+cv%02d=%d", tonumber(t[1]) or 0, tonumber(t[2]) or 0)
        end
        return concat(val, ";")
        -- return format("+cv%02d=%d", tonumber(t[1]) or 0, tonumber(t[2]) or 0)
        -- local ret
        -- for i,v in ipairs(val) do
        --   local t = lpeg_match(Ct(splitat(p_colon,true)), v)
        --   ret[format("+cv%02d", tonumber(t[1]) or 0)] = tonumber(t[2]) or 0
        --   -- val[i] = format("+cv%02d=%d", tonumber(t[1]) or 0, tonumber(t[2]) or 0)
        -- end
        -- return ret
        -- return helper(format("cv%02d", tonumber(t[1]) or 0), t[2])
        -- local ret = {}
        -- if type(val) == "string" then val = {val} end
        -- for _,v in ipairs(val) do
        --   -- for i,j in ipairs(t) do t[i] = tonumber(j) end
        --   local f = format("cv%02d", tonumber(t[1]) or 0)
        --   ret[f] = {}
        --   ret[f][t[2] or "0"] = "+"
        --   -- val[n] = format("+cv%02d=%d", t[1] or 0, t[2] or 0)
        -- end
        -- -- return concat(val, ";")
        -- return ret
      end,
      ["stylistic"]         = function(val) 
        if type(val) ~= "table" then val = {val} end
        for i,v in ipairs(val) do
          val[i] = format("+salt=%02d", tonumber(v) or 0)
        end
        return concat(val, ";")
        -- return format("+salt=%d", tonumber(val) or 0)
        -- return helper("salt", val)
        -- return {["+salt"] = format("%02d", tonumber(val))}
        -- if type(val) == "string" then val = {val} end
        -- if type(val) == "string" then return format("+salt=%02d", tonumber(val)) end
        -- for i,v in ipairs(val) do val[i] = format("+salt=%02d", tonumber(v)) end
        -- return val
        -- return concat(val, ";")
      end,
      ["sset"]              = function(val) 
        if type(val) ~= "table" then val = {val} end
        for i,v in ipairs(val) do
          val[i] = format("+ss%02d", tonumber(v) or 0)
        end
        return concat(val, ";")
        -- return format("+ss%02d", tonumber(val) or 0)
        -- if type(val) == "string" then val = {val} end
        -- for i,v in ipairs(val) do val[i] = format("+ss%02d", tonumber(val)) end
        -- return val
        -- "true" is just to keep append_fea() happy.
        -- return {[format("ss%02d", tonumber(val))] = "true"}
        -- local ret = {}
        -- if type(val) == "string" then
        --   ret[format("ss%02d", tonumber(val))] = "+"
        --   -- return format("+ss%02d", tonumber(val))
        -- else 
        --   for i,v in ipairs(val) do 
        --   -- val[i] = format("+ss%02d", tonumber(v))
        --   ret[format("ss%02d", tonumber(val))] = "+"
        --   end
        -- end
        -- return ret
        -- return concat(val, ";")
      end,
      ["contextual"]        = "calt",
      ["contextualswash"]   = "cswh",
      ["linefinal"]         = "falt",
      ["wordfinal"]         = "fina",
      ["justification"]     = "jalt",
      -- The spec suggests this should take a number, but fontspec does it
      -- like this.
      ["swash"]             = "swsh",
    },
    figures  = {
      ["lining"]        = "lnum", 
      ["oldstyle"]      = "onum", 
      ["osf"]           = "onum", 
      ["prop"]          = "pnum", 
      ["proportional"]  = "pnum", 
      ["tab"]           = "tnum",
      ["tabular"]       = "tnum",
      ["superscript"]   = "sups",
      ["subscript"]     = "subs",
      ["zero"]          = "zero",
    },
    forms = {
      ["capstopetite"]  = "c2pc",
      ["capstosc"]      = "c2sc",
      ["case"]          = "case",
      ["hist"]          = "hist",
      ["historical"]    = "hist",
      ["random"]        = "rand",
      ["smalltopetite"] = "pcap",
      ["titling"]       = "titl",
      ["unicase"]       = "unic",
    },
    language    = {
      dflt          = "dflt",
    },
    ligatures  = {
      ["common"]        = "liga",
      ["contextual"]    = "clig",
      ["discretionary"] = "dlig",
      ["hist"]          = "hlig",
      ["historic"]      = "hlig",
      ["required"]      = "rlig",
      ["tex"]           = "tlig",
    },
    mode       = {
      ["base"]          = "base",
      ["harf"]          = "harf",
      ["harfbuzz"]      = "harf",
      ["node"]          = "node",
    },
    script      = {
      dflt          = "dflt",
    },
    -- Use a metamethod here, probably?
    -- numbers    = fea_lookup.figures,
    spacings = {
      ["capsspacing"]   = "cpsp",
      ["kern"]          = "kern",
    },
  }
  -- }}}
  ---@table features_math_lookup {{{
  local features_math_lookup = {
    alternates = {
      ["charactervariant"]  = features_text_lookup.alternates.charactervariant,
      ["stylistic"]         = features_text_lookup.alternates.stylistic,
      ["sset"]              = features_text_lookup.alternates.sset,
    },
    language    = {
      dflt          = "dflt",
    },
    mode       = {
      ["base"]          = "base",
    },
    script      = {
      dflt          = "math",
    },
  }
  -- }}}
  ---@function parse_features(t_fea,mode,fea_type) {{{
  ---@param       t_fea     <table>
  ---@param       mode      <int>
  ---@param       fea_type  <string>  (optional)
  ---@return      (string) <feature spec.>
  ---@description Turns a features kv list into a fea spec string,
  local function parse_features(t_fea,mode,fea_type)
    if not t_fea then return nil end
    -- -- Shouldn't this be ~= ???
    -- if mode and (not fea_type) and type(mode) == "number" then
    --   fea_type = mode
    --   mode = nil
    -- end
    local features_lookup = mode == 1 and features_math_lookup or
      features_text_lookup
    -- Paid â cheisio leihau nifer o dablau yma!!!
    local t_feat = {}
    local lookup = (fea_type and features_lookup[fea_type]) and 
      features_lookup[fea_type] or features_lookup
    -- sortedpairs for regression testing ...
    for key,val in sortedpairs(t_fea) do
      if key ~= "" then
        local nokey = (gsub(key, "^no", ""))
        local code = lookup[key]
        local nocode = lookup[nokey]
        if not code and nocode then
          code = nocode
          key = nokey
          val = "false"
        end
        if code and type(code) == "string" then
          if fea_type == "script" or fea_type == "language" then
            insert(t_feat, format("%s=%s", fea_type, code))
          else
            -- t_feat[code] = val
            insert(t_feat, format("%s=%s", code, val))
          end
        elseif code then
          insert(t_feat, code(val))
          -- local t = code(val)
          -- for k,v in sortedpairs(t) do
          --   if t_feat[k] then
          --     if type(v) == "string" then
          --       if v == "true" or v == "false" then
          --         t_feat[k] = v
          --       elseif t_feat[k] and type(t_feat[k]) == "string" then
          --         t_feat[k] = {t_feat[k], v}
          --       elseif t_feat[k] and type(t_feat[k]) == "table" then
          --         insert(t_feat[k],v)
          --       else t_feat[k] = v
          --       end
          --     else
          --       msg_assert(type(v) == "table" and type(t_feat[k]) == "table",
          --         {"Something went wrong when parsing the features list.\n\z
          --           I expected 2 tables, but found a ", type(v), " and a ",
          --           type(t_feat[k]), "!"}, "bug")
          --       for a,b in sortedpairs(v) do
          --         t_feat[k][a] = b
          --       end
          --     end
          --   else
          --     t_feat[k] = v
          --   end
          -- end
          -- insert(t_feat, tag)
        else
          t_fea[key] = nil
          msg(concat({"Unknown key \'", key, "\' in ", fea_type or "features",
            ": ignoring"}), "warn")
        end
      end
    end
    -- lfc_log_inspect(t_feat)
    -- return flattened(t_feat)
    return concat(t_feat, ";")
  end
  -- }}}

  --- tex \__lfc_set_fam_cfg:nn {{{
  ---@description Returns a function which takes a param/val specification and 
  ---@description stores it.
  luafunction_to_cs("__lfc_set_fam_cfg:nn", do_with_two_scanner(
    function(key, value)
      local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
      local curr = nfss_doc_families.curr
      curr = nfss_doc_families[curr]
      if find(key, "^fake") then
        curr.cfg_scoped = curr.cfg_scoped or {}
        curr.cfg_scoped.fake = curr.cfg_scoped.fake or {}
        curr.cfg_scoped.fake[key] = value
      elseif key ~= "fea" and key ~= "fea_base" then
        curr[key] = lower(tostring(value))
      elseif value then
        local mode = key == "fea_base" and 2 or ((curr.default and
          curr.default == "math") and 1 or 0)
        append_fea(lower(tostring(value)), mode)
        -- curr.fea = format("%s%s;", curr.fea or "", lower(tostring(value)))
      end
      msg_debug("Scanned (std/late) family configuration: ", "doc", curr)
    end)
  )
  -- }}}

  --- tex \__lfc_set_fam_scoped_fea:nn {{{
  ---@description scope: {<series or *>, <shape or *>}
  ---@description Returns a function which takes a scope/fea specification and 
  ---@description stores it.
  luafunction_to_cs("__lfc_set_fam_scoped_fea:nn", do_with_two_scanner(
    function(scope_hash, value)
      local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
      local curr = nfss_doc_families.curr
      curr = nfss_doc_families[curr]

      curr.cfg_scoped = curr.cfg_scoped or {}
      local cfg = curr.cfg_scoped[scope_hash] or nil
      if not cfg then
        curr.cfg_scoped[scope_hash] = {
          fea_list = {},
        }
        cfg = curr.cfg_scoped[scope_hash]
      end

      -- if not cfg.fea then
      --   cfg.fea = format("%s;", lower(tostring(value)))
      -- else
      --   cfg.fea = format("%s%s;", cfg.fea, lower(tostring(value)))
      -- end
      append_fea(lower(tostring(value)), 0, cfg)

      msg_debug("Scanned scoped (std/late) font configuration: ", "doc",
      nfss_doc_families[curr])
    end)
  )
  -- }}}

  -- tex \__lfc_set_fam_features:nnnn {{{
  ---@description Returns a function which takes a key-val specification, 
  ---@description   turns it into a fea spec and stores it.
  luafunction_to_cs("__lfc_set_fam_features:nnnn", do_with_n_scanner(
    function(scope_hash, fea_type, list, mode)
      local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
      local curr = nfss_doc_families.curr
      curr = nfss_doc_families[curr]
      mode = tonumber(mode)

      local cfg = curr
      if scope_hash == "*:*" or mode ~= 0 then
        -- curr.fea_base = curr.fea_base or (mode == 0 and str_fea_base_default or
        --   nil)
        -- curr.fea = curr.fea or (mode == 0 and str_fea_default or
        --   str_fea_math_default)
        cfg = curr
      else
        curr.cfg_scoped = curr.cfg_scoped or {}
        cfg = curr.cfg_scoped[scope_hash] or nil
        if not cfg then
          curr.cfg_scoped[scope_hash] = {
            fea_list = {},
          }
          cfg = curr.cfg_scoped[scope_hash]
        end
      end

      if fea_type == "" then fea_type = nil end
      list = checkedsplit(",", lpeg_match(stripper(p_whitespace),
        lower(tostring(list))))
      local t = {}
      for i,j in ipairs(list) do
        list[i] = lpeg_match(Ct(splitat(p_equal,true)), j)
        local tag, value = list[i][1] or j, list[i][2] or "true"
        if tag and tag ~= "" then 
          if not t[tag] or value == "true" or value == "false" then
            t[tag] = value 
          elseif type(t[tag]) == "table" then
            insert(t[tag], value)
          else
            t[tag] = {t[tag], value}
          end
        end
      end
      local feas = parse_features(t, mode, fea_type)
      if feas and feas ~= "" then
        -- append_fea(lower(tostring(value)))
        append_fea(feas, mode, cfg)
        -- cfg.fea = format("%s%s;", cfg.fea or "", feas)
        -- cfg.fea_base = cfg.fea_base and format("%s%s;", cfg.fea_base, feas) or nil
      end
      msg_debug(concat({"Scanned kv features family configuration", scope_hash and " "
      or "", scope_hash or "", ": "}), "doc", nfss_doc_families[curr], key)
    end, 4)
  )
  -- }}}

  -- }}}

  -- Configuration functions.
  ---@function configure_doc_families_aux() {{{
  ---@description Configures requested fonts.
  ---@description Sets defaults for rm/sf/tt, if applicable.
  ---@description This doesn't work if I make this a direct fn. rather than a
  ---@description generator. Something to do with (Lua) scope, maybe?
  local function configure_doc_families_aux(fontset)
    local dflt = fontset == "default" and true or false
    local babel_auto = find(fontset, "%a%:%a")
    local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
    local remove = table.remove
    msg_debug("Configuring doc families ...", "doc",
      nfss_default_families,
      nfss_doc_families,
      fam_defaults)
    local config = {fea = nil, scale = nil, force = nil, typeset_mode = nil}
    local do_math = nfss_default_families.math and true or dflt
    for t_name,cfg in sortedpairs(nfss_doc_families) do
      -- If fontset is a copy, configuration may or may not have been done for some
      --    families, so check this explicitly.
      if t_name ~= "curr" and not cfg.nfss_fam then
        -- if cfg.features then -- is this ever true?
        --   if cfg.fea then
        --     cfg.fea = format("%s%s;", cfg.fea, concat(cfg.features, ";"))
        --   else
        --     cfg.fea = format("%s;", concat(cfg.features, ";"))
        --   end
        -- end
        config.scale = cfg.scale or nil
        config.force = cfg.force or nil
        config.cfg_scoped = cfg.cfg_scoped or nil

        local hyphenchar = cfg.hyphenchar or nil
        if cfg.loadsettings then
          if type(cfg.loadsettings) ~= "table" then
            cfg.loadsettings = {cfg.loadsettings}
          end
        end
        if hyphenchar == "false" then
          cfg.loadsettings = cfg.loadsettings or {}
          insert(cfg.loadsettings, tok_nohyphenchar)
        end
        cfg.hyphenchar = nil
        config.loadsettings = cfg.loadsettings or nil

        -- text: 0, maths: 1
        config.typeset_mode = cfg.typeset_mode or 0

        config.default = cfg.default or nil
        -- Can't say a = a or default if a might be false.
        config.maths = cfg.maths ~= nil and (cfg.maths == "true" and true or
          (cfg.maths == "false" and false or cfg.maths)) or ((cfg.default and 
          cfg.default ~= "math") and do_math or false)
        -- Needed below.
        cfg.maths = config.maths

        cfg.fea = concat_fea(cfg.fea_list)
        cfg.suffix = concat_suffix(cfg.suffixes, cfg.typeset_mode == 0 and
          list_fea_default or list_fea_math_default)
        -- if cfg.fea then
        --   cfg.fea, cfg.suffix = parse_fea(cfg.fea, typeset_mode)
        -- else
        --   cfg.fea = config.typeset_mode == 0 and str_fea_default or
        --     str_fea_math_default
        --   cfg.suffix = ""
        -- end
        if cfg.maths then
          msg_assert(cfg.fea_base_list and cfg.suffixes_base,
            {"Math alphabets requested but not configured for ", 
            t_name, "!"}, "bug")
          cfg.fea_base = concat_fea(cfg.fea_base_list)
          cfg.suffix_base = concat_suffix(cfg.suffixes_base, {})
          -- if cfg.fea_base then
          --   cfg.fea_base, cfg.suffix_base = parse_fea(cfg.fea_base, 2)
          -- else
          --   cfg.fea_base = str_fea_base_default
          --   cfg.suffix_base = "-base"
          -- end
        end
        if cfg.cfg_scoped then
          local cfg_scoped = cfg.cfg_scoped
          for scope,cfg_scope in sortedpairs(cfg_scoped) do
            -- How did this work before??!!
            if scope ~= "fake" then
              cfg_scope.fea =
                cfg_scope.fea_list and concat_fea(cfg_scope.fea_list) or nil
              if not cfg_scope.fea or cfg_scope.fea == "" then
                cfg_scoped[scope] = nil
                msg({"Discarding useless configuration scope for ", cfg.name,
                  " (", cfg.cleanname, ")."}, "warn")
              end
            end
          end
        end

        config.fea = cfg.fea
        config.suffix = cfg.suffix
        config.fea_base = cfg.fea_base or nil
        config.suffix_base = cfg.suffix_base or nil

        -- Was cfg.name
        -- Even though non-default font sets are not configured unless used,
        --    it is still worth postponing fd creation since not all families 
        --    may be used.
        -- For the default set, things are different as LaTeX does things based
        --    on the various text defaults etc. at begindocument, so these should
        --    be written immediately.
        local nfss_fam, nfss_fam_root = font_config(cfg.cleanname, config,
          (cfg.default and (dflt or babel_auto)) and true or false)

        if nfss_fam ~= nil then 
          cfg.nfss_fam = nfss_fam

          if config.typeset_mode == 0 then
          -- text mode
            if cfg.default then
              cfg.nfss_fam_base = cfg.suffix_base and format("%s%s", nfss_fam_root,
                cfg.suffix_base) or nil
            else
              msg({"Creating NFSS family ", nfss_fam}, "debug")
              luafunction_to_cs(cfg.csname or cfg.cleanname, function()
                return sprint(-2, flattened({tok_fontfamily, embrace(nfss_fam),
                tok_selectfont}), "global", "protected")
              end)
            end

          -- Support specific maths families?
          -- elseif cfg.typeset_mode == 1 then

          end

        else
          msg({"No family found for ", cfg.name or cfg.cleanname or t_name, "!"}, "warn") 
          nfss_doc_families[t_name] = nil
        end
      end
    end

    msg_debug("NFSS doc families: ", "doc", nfss_doc_families)

    -- Create fn always as additional sets may be created later, so counting
    --    metas is no good (and I do not want to do what um etc. all do and
    --    delay til begindocument - that just causes more problems.
    local out = {}
    local out_math = {}
    -- do_math is used in the non-default case to trigger a switch to a true 
    --    default for switching the math text alphabets to match the new text
    --    fonts, if the math font is specified for the font set.
    -- In the default case, we do not need to track here (I think?).
    msg(dflt and "Setting default families ..."
      or {"Configuring font set ", fontset, " ..."}, "log")
    for fam,cfg in sortedpairs(nfss_default_families) do
      if cfg.nfss_fam then
        local fam_name = cfg.nfss_fam

        if cfg.typeset_mode == 0 then

          -- For the default series, set maths alphabets to text fonts by
          --    default.
          -- O/w, default to true if the maths font is set and the option isn't
          --    specified; otherwise false.
          -- Since we iterate over sortedpairs, we're guaranteed the math font
          --    to be set before the text fonts, if there is one.
          local maths = cfg.maths -- or (dflt and true or do_maths)

          -- Need double subs to accommodate case where there is no suffix.
          local fam_name_base = maths and cfg.nfss_fam_base or nil
          local bold     = embrace(cfg.bfseries or "b")
          local medium   = embrace(cfg.mdseries or "m")

          local t = flattened({
            tok_renewcommand, fam_defaults[fam], embrace(fam_name),
            tok_renewcommand, fam_to_series[fam][1], medium,
            tok_renewcommand, fam_to_series[fam][2], bold})

          -- For current use of font set.
          msg(concat({
            "Setting ", fam, " for font set \'", fontset, "\' to ", fam_name, ".\n",
            "Setting mdseries for ", fam, " for font set \'", fontset, "\' to ", 
            cfg.mdseries or "m", ".\n",
            "Setting bfseries for ", fam, " for font set \'", fontset, "\' to ",
            cfg.bfseries or "b", ".\n"}), "log")

          if not babel_auto then sprint(-2, t) end

          -- For later restoration of the font set.
          append(out, t)

          if maths then
            msg(concat({"Setting math for font set \'", fontset, "\' to ", 
              fam_name_base, "."}), "log")
            cfg.fam_name_base = fam_name_base
            -- Here we must split, since the non-default case requires a not-
            --    yet-defined maths version.
            if dflt then
              sprint(-2, flattened({fam_to_maths[fam], embrace(fam_name_base)}))
            else
              out_math[fam] = {fam_name_base, medium, bold}
            end
          end


        elseif cfg.typeset_mode == 1 then
          -- Use of Unicode maths fonts in maths mode.
          -- This assumes lua-unicode-math.
          msg(concat({"Setting maths fonts for meta family \'", fontset,
            "\' to ", fam_name, "."}), "log")

          local bold    = cfg.bold or "b"
          local normal  = cfg.normal or "m"

          if dflt then
            sprint(-2, flattened({tok_declare_lum_fnts, embrace(fam_name),
              embrace(fam_name), embrace(normal), embrace(bold)}))
          else
            -- Can't set this yet as we need to declare new maths versions first.
            out_math.math = {fam_name, normal, bold}
          end

        end
      else msg({"No family found for ", fam, "!"})
        -- This was only for the default, but that seems wrong?
        nfss_default_families[fam] = nil
      end
    end

    -- If a text family isn't specified, we use LaTeX's defaults when restoring.
    local t = {}
    if not nfss_default_families.rm then
      t = flattened({tok_renewcommand, fam_defaults.rm, embrace("lmr")})
    end
    if not nfss_default_families.sf then
      insert(t, flattened({tok_renewcommand, fam_defaults.sf, embrace("lmss")}))
    end
    if not nfss_default_families.tt then
      insert(t, flattened({tok_renewcommand, fam_defaults.tt, embrace("lmtt")}))
    end
    append(out, flattened(t))
    -- For the default font set, we do nothing now, but for a non-default set, we
    --    switch (possibly back) to the LaTeX defaults now, too.
    if not dflt and not babel_auto then
      sprint(-2, flattened(t))
    end

    -- We only touch the maths config if either the user requests this explicitly
    --    or this is a non-default font set, so we need to (possibly re-)set the
    --    default.
    -- This will not quite work, though:
    --    Suppose the user configures nothing special for maths by default, but 
    --    adds a special maths config to an alternative font set.
    --    Then the default math font will be lmm, since this is what 
    --    lua-unicode-math uses by default, but it will not be included in the
    --    restoration fn for the default set.
    -- So for the dflt case, we always restore the normal/bold math versions when
    --    resetting.
    -- ^^ I don't understand this.
    --    We don't **need* to restore the lum set ... oh, wait, we do for 
    --    \mathnormal etc. to work as expected ... pah.

    local vnormal = dflt and "normal" or "normal@" .. fontset
    local vbold = dflt and "bold" or "bold@" .. fontset

    -- out_math is specific to non-default fontsets.
    if dflt or count(out_math) > 0 then
      if not dflt then
        -- These need special treatment as we need to create new math versions.
        msg(concat({"New math versions: ", vnormal, " and ", vbold, "."}), "log")
        -- Note this is anyway delayed for non-default font sets, so these are only
        --    created if the font set is actually used in the document.
        -- Font sets beyond the default require lua-unicode-math, so this is the
        --    default.
        local vmath   = out_math.math or {"lmm", "m", "b"}
        local vrm = out_math.rm or {"lmr-base", embrace("m"), embrace("bx")}
        local vsf = out_math.sf or {"lmss-base", embrace("m"), embrace("bx")}
        local vtt = out_math.tt or {"lmtt-base", embrace("m"), embrace("bx")}
        sprint(-2, flattened({
          tok_declaremathversion, embrace(vnormal), tok_declaremathversion,
            embrace(vbold),
        -- Series
          tok_set_lum_fnts, embrace(fontset), embrace(vmath[1]),
            embrace(vmath[2]), embrace(vmath[3]),
        -- TODO SERIES SHAPE
          tok_mathrm_ver, embrace(fontset), embrace(vrm[1]), vrm[2], vrm[3],
            embrace("n"), embrace("it"),
          tok_mathsf_ver, embrace(fontset), embrace(vsf[1]), vsf[2],
            vsf[3], embrace("n"),
          tok_mathtt_ver, embrace(fontset), embrace(vtt[1]), vtt[2],
            vtt[3], embrace("n")})) -- for now
        sprint(-2, flattened({tok_mathversion, embrace(vnormal),
          tok_renewcommand, tok_boldmath_inner, tok_group_begin,
          tok_atnomath, tok_boldmath, tok_mathversion, embrace(vbold),
          tok_group_end,
          tok_renewcommand, tok_normalmath_inner, tok_group_begin,
          tok_atnomath, tok_normalmath, tok_mathversion, embrace(vnormal),
          tok_group_end}))
      end
      -- This now catches both default and non-default fontsets.
      insert(out, flattened({tok_mathversion, embrace(vnormal),
        tok_renewcommand, tok_boldmath_inner, tok_group_begin,
        tok_atnomath, tok_boldmath, tok_mathversion, embrace(vbold),
        tok_group_end,
        tok_renewcommand, tok_normalmath_inner, tok_group_begin,
        tok_atnomath, tok_normalmath, tok_mathversion, embrace(vnormal),
        tok_group_end}))
    end

    if not dflt and not babel_auto then
      sprint(-2, tok_normalfont)
    end

    if dflt then
      msg({"Creating meta family default so defaults can be reset, if \z
        needed.\nFont set: ", fontset, "."}, "log")
    else
      msg(concat({"Creating meta family.\nFont set: \'", fontset, "\'."}), "log")
    end

    -- TODO SHAPE RESTORE??
    insert(out, tok_normalfont)
    -- These should always be global, protected.
    luafunction_to_cs(concat({"__lfc_font_set_", fontset, ":"}),
      function() return sprint(-2, flattened(out), "global", "protected")
    end)

  end
  -- }}}

  -- tex \__lfc_configure_doc_families: {{{
  ---@description The purpose of this wrapper is to enable us to delay 
  ---@description   non-default font set (aka fontset) configuration and avoid it
  ---@description   completely if the font set is never used.
  ---@description This method delays font_config() in addition to the usual
  ---@description   things.
  ---@description However, I do not really expect that it will work ...
  -- A macro to actually configure the font families.
  luafunction_to_cs("__lfc_configure_doc_families:", function()
    local fontset = font_sets.__curr
    if fontset == "default" or find(fontset, "%a%:%a") then
      configure_doc_families_aux(fontset)
    else
      local function fn() return configure_doc_families_aux(fontset) end
      luafunction_to_cs(concat({"__lfc_font_set_", fontset, ":"}), fn, "global", "protected")
    end
  end)
  -- }}}

end
-- }}}

-- Generate TeX macros to use Lua functions to set rm, sf and tt.
-- {{{
luafunction_to_cs("__lfc_set_rm:n",   get_fam_default_scanner("rm"))
luafunction_to_cs("__lfc_set_sf:n",   get_fam_default_scanner("sf"))
luafunction_to_cs("__lfc_set_tt:n",   get_fam_default_scanner("tt"))
luafunction_to_cs("__lfc_set_math:n", get_fam_default_scanner("math"))
-- }}}

-- Auxiliary utility functions.
-- Reuse fn. rather than messing about with complicated sequence lookups in LaTeX.
-- This simplifies the key-val code, but erroneous input is left there (for now).
-- tex \__lfc_parse_spec:nn {{{
luafunction_to_cs("__lfc_parse_spec:nn", 
  do_with_two_scanner(function(kind,descriptor)
    local kinds = {
      ["case"]    = variants,
      ["shape"]   = styles,
      ["weight"]  = weights,
      ["width"]   = widths
    }
    return sprint(-2, parse_spec(kinds[kind],descriptor))
  end)
)
-- }}}

-- tex \__lfc_parse_series:nn {{{
luafunction_to_cs("__lfc_parse_series:nn",
  do_with_two_scanner(function(series,value)
    local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
    local curr = nfss_doc_families and nfss_doc_families.curr
    curr = curr and nfss_doc_families[curr]
    if curr then curr[series] = value end
  end)
)
-- }}}
-- tex \__lfc_parse_series:nnn {{{
luafunction_to_cs("__lfc_parse_series:nnn", 
  do_with_n_scanner(function(series,weight,width)
    weight = lower(weight)
    width = lower(width)
    series = lower(series)
    local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
    local curr = nfss_doc_families and nfss_doc_families.curr
    curr = curr and nfss_doc_families[curr]
    if curr then 
      curr[series] = parse_nfss(weights[weight] or "m", widths[width] or "m", "m")
    end
  end, 3)
)
-- }}}

-------------------------------------------------------------------------------
-- Babel auto-font-switching-on-locale-change (emulation) 
-- \__lfc_babel_auto:nn \__lfc_nfss_set_curr_spec:nnn \__@@_track_fontid:
-------------------------------------------------------------------------------
-- babel auto-switching on locale change {{{

-- tex \__lfc_babel_auto:nn {{{
-- font.current(), font.max(), font.nextid() -> font ids
-- font.id(<string> csname) -> font id or -1
luafunction_to_cs("__lfc_babel_auto:nn",
  do_with_two_scanner(function(locale,fontset)
    msg_assert(Babel, "Babel table not found", "bug")
    fontset = tostring(fontset)
    -- Should not be needed - nothing should assume this.
    local fontset_orig = font_sets.__curr
    font_sets.__curr = fontset
    local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
    lfc_locales = lfc_locales or {
      -- ["curr"] = -1,
      nfss_attr_hash2id = {},   -- hash -> id
      nfss_attr_id2hash = {},   -- id   -> hash
      attr_nfss         = luatexbase.new_attribute("nfss_hash_id"),
      font_name2id      = {},
    }
    do
      local fontidentifier  = tex.fontidentifier
      local mt  = {
        __index = function(name2id, key)
          local cnext, fmax   = (rawget(name2id, __last) or 0) + 1, font.max()
          if cnext <= fmax then
            for i = cnext, fmax do
              name2id[(gsub(fontidentifier(i), "^\\", ""))] = i
            end
            name2id.__last = fmax
          end
          return rawget(name2id, key) or -1
        end,
        __last   = 0,
      }
      setmetatable(lfc_locales.font_name2id, mt)
    end
    if not lfc_callback_babel_active then
      msg("Enabling babel locale mapping.", "log")
      add_callback_babel()
    end
    for n,curr in ipairs(Babel.locale_props) do
      if curr.name and curr.name == locale then
        lfc_locales[n] = {
          name = locale,
          localeid = n,
          babel_locale_props = Babel.locale_props[n],
          hash_to_fontid = {},
          -- TeX side needs to make sure this is correct!
          font_set = font_sets.__curr,
        }
        if nfss_default_families.rm then  
          lfc_locales[n].rm = {
            ["nfss_fam"] = nfss_default_families.rm.nfss_fam,
            ["mdseries"] = nfss_default_families.rm.mdseries or "m",
            ["bfseries"] = nfss_default_families.rm.bfseries or "b"
          }
        end
        if nfss_default_families.sf then  
          lfc_locales[n].sf = {
            ["nfss_fam"] = nfss_default_families.sf.nfss_fam,
            ["mdseries"] = nfss_default_families.sf.mdseries or "m",
            ["bfseries"] = nfss_default_families.sf.bfseries or "b"
          }
        end
        if nfss_default_families.tt then  
          lfc_locales[n].tt = {
            ["nfss_fam"] = nfss_default_families.tt.nfss_fam,
            ["mdseries"] = nfss_default_families.tt.mdseries or "m",
            ["bfseries"] = nfss_default_families.tt.bfseries or "b"
          }
        end
        break
      end
    end
    -- Should not be needed.
    font_sets.__curr = fontset_orig
  end)
)
-- }}}

-- tex \__lfc_nfss_set_hash:n {{{
luafunction_to_cs("__lfc_nfss_set_curr_spec:nnnn",
  do_with_n_scanner(function(fam, series, shape, size)
    msg_assert(lfc_locales, "lfc_locales not configured!", "bug")
    lfc_locales.curr_nfss = {fam, series, shape, size}
    local nfss_hash = concat({fam, series, shape, size}, ":")
    lfc_locales.nfss_hash = nfss_hash
    local id = lfc_locales.nfss_attr_hash2id[nfss_hash]
    if not id then
      insert(lfc_locales.nfss_attr_id2hash, nfss_hash)
      id = #lfc_locales.nfss_attr_id2hash
      lfc_locales.nfss_attr_hash2id[nfss_hash] = id
    end
    tex.attribute[lfc_locales.attr_nfss] = id
  end, 4)
)
-- }}}

-- tex \__lfc_track_fontid: {{{
luafunction_to_cs("__lfc_track_fontid:", function()
    local nfss_hash, curr_nfss = lfc_locales.nfss_hash, lfc_locales.curr_nfss
    local nfss_id = tex.attribute[lfc_locales.attr_nfss]
    local name2id = lfc_locales.font_name2id
    for n,locale in pairs(lfc_locales) do
      if type(n) == "number" then
        local id, nfss_hash_adj = lookup_fontid(locale, nfss_id)
        if id == -1 then
          local spec
          nfss_hash_adj = nfss_hash_adj or nfss_hash
          if nfss_hash == nfss_hash_adj and curr_nfss then
            spec = curr_nfss
          elseif nfss_hash_adj then
            spec = lpeg_match(Ct(splitat(p_colon,false)), nfss_hash_adj)
          else
            spec = {"rm", "mddefault", "m", "n", "10"}
          end
          local fam = locale[spec[1]] and locale[spec[1]].nfss_fam or nil
          if not fam then return 0 end
          local series = spec[2] == "mddefault" and locale[spec[1]].mdseries or
            (spec[2] == "bfdefault" and locale[spec[1]].bfseries or spec[2])
          local shape = spec[3]
          local size = spec[4]
          local name = concat({"TU", fam, series, shape, size}, "/")
          msg(concat({"Configuring \\/TU/", fam, "/", series, "/", shape,
            " in size ", size, "pt for locale ", n, "..."}), "log")
          id = name2id[name]
          if id == -1 then
            sprint(-2, flattened({
              tok_fontencoding, toks_enc_tu, tok_fontfamily, embrace(fam),
              tok_fontseries, embrace(series), tok_fontshape,  embrace(shape),
              tok_selectfont}))
            id = name2id[name]
          end
          if id > 0 then 
            locale.hash_to_fontid[nfss_hash] = id
            locale.hash_to_fontid[nfss_hash_adj] = id
          end
          msg(concat({"... nfss_hash: ", nfss_hash, "\n... fontid: ",
            type(locale.hash_to_fontid[nfss_hash]) == "number" and
            locale.hash_to_fontid[nfss_hash] or "postponed"}), "log")
        end
      end
    end
  end
)
-- }}}

-- }}}
-------------------------------------------------------------------------------

-- logging/debugging {{{

---@function \__lfc_set_log_level:n {{{
luafunction_to_cs("__lfc_set_log_level:n", do_with_one_scanner(
  function(level)
    -- Make sure these are set as used all over.
    lfc_log_level = msg_level[level] and level or lfc_log_level
    lfc_debug = (lfc_log_level == "debug") and true or false
    -- Note this will set all cats true if "debug".
    return msg_config(lfc_log_level, { state = lfc_debug })
  end)
)
-- }}}

-- tex \__lfc_log_nfss_families:n {{{
luafunction_to_cs("__lfc_log_nfss_families:n", function()
  return do_with_one_scanner(
    function(fontset)
      local inspect = lfc_log_inspect
      font_sets.__curr = fontset
      local nfss_doc_families, nfss_default_families = get_curr_nfss_families()
      write_nl(format("*** %s: nfss_doc_families ***\n", fontset, nfss_doc_families))
      inspect(nfss_doc_families)
      write_nl(format("*** %s: nfss_default_families ***\n", fontset, nfss_default_families))
      inspect(nfss_default_families)
      wrtie_nl("*** ends ***\n")
    end)
end, "protected")
-- }}}
-- tex \__lfc_log_font_sets: {{{
luafunction_to_cs("__lfc_log_font_sets:", function()
  local inspect = lfc_log_inspect
  write_nl("*** font sets ***\n")
  inspect(font_sets)
  write_nl("*** ends ***\n")
end, "protected")
-- }}}

-- An expl3 function to set the log level.

---@function \__lfc_debug_set_cats_scanner:n {{{
luafunction_to_cs("__lfc_debug_set_cats_scanner:n", do_with_one_scanner(
  function(cats)
    local t = lpeg_match(Ct(splitat(p_comma,false)), cats)
    for n,i in ipairs(t) do 
      if i == "" then t[n] = nil
      else
        t[n] = lpeg_match(stripper(p_space), i) 
        t[i] = nil
      end
    end
    local h = tohash(t)
    return msg_config(lfc_log_level, {
      state = lfc_debug and true or false,
      categories = h,
    })
  end)
)
-- }}}

-- Macros to toggle debugging.
luafunction_to_cs("__lfc_debug_set_true:", function() 
  lfc_debug = true 
  lfc_log_level = "debug"
end)
luafunction_to_cs("__lfc_debug_set_false:", function() 
  lfc_debug = false 
  lfc_log_level = (lfc_log_level == "debug") and "info" or lfc_log_level
end)

--- }}}

--- }}}
-------------------------------------------------------------------------------
-- Setup on load
-------------------------------------------------------------------------------
-- {{{
local cache_path = get_cache_path()
lfc_cache = read_cache()
-- }}}

-------------------------------------------------------------------------------
-------------------------------------------------------------------------------

-- vim: et:foldmethod=marker:
