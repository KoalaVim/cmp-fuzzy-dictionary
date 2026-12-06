local backends = require('fuzzy_nvim.backends')
local uv = vim.uv or vim.loop
local bit = require('bit')

local MASK_CHUNK = 20000
-- Words scanned per event-loop tick while matching, so typing never waits on it
local MATCH_CHUNK = 15000

local defaults = {
	paths = {},
	max_items = 15,
	fuzzy_extra_arg = 0,
	fuzzy_backend = nil,
}

local source = {}

source.new = function(opts)
	local self = setmetatable({}, { __index = source })
	self.words = {}
	self.masks = {}
	self.generation = 0
	self.opts = vim.tbl_deep_extend('keep', opts or {}, defaults)
	self:_load_dicts()
	return self
end

function source:_load_dicts()
	for _, path in ipairs(self.opts.paths) do
		path = vim.fn.expand(path)
		self:_load_dict(path)
	end
end

function source:_load_dict(path)
	local work = uv.new_work(function(dict_path)
		local uv_inner = vim.uv or vim.loop
		local fd = uv_inner.fs_open(dict_path, 'r', 438)
		if not fd then
			return nil
		end
		local stat = assert(uv_inner.fs_fstat(fd))
		local data = assert(uv_inner.fs_read(fd, stat.size, 0))
		assert(uv_inner.fs_close(fd))
		return data
	end, function(data)
		if not data then
			return
		end
		local first = #self.words + 1
		for word in vim.gsplit(data, '\r?\n', { trimempty = true }) do
			self.words[#self.words + 1] = word
		end
		self.cache = nil
		self:_build_masks(first)
	end)
	work:queue(path)
end

-- Bit i is set when the word contains letter i (a-z, any case)
local function letter_mask(text)
	local mask = 0
	for i = 1, #text do
		local b = text:byte(i)
		if b >= 65 and b <= 90 then
			b = b + 32
		end
		if b >= 97 and b <= 122 then
			mask = bit.bor(mask, bit.lshift(1, b - 97))
		end
	end
	return mask
end

-- In chunks, so loading a large dictionary never blocks typing
function source:_build_masks(from)
	local words, masks = self.words, self.masks
	local last = math.min(from + MASK_CHUNK - 1, #words)
	for i = from, last do
		masks[i] = letter_mask(words[i])
	end
	if last < #words then
		vim.schedule(function()
			if self.words == words then
				self:_build_masks(last + 1)
			end
		end)
	end
end

-- Calls step(from, to) over 1..total in slices, one per event-loop tick, then done();
-- stops early (without done) once stale() says a newer request took over
local function in_slices(total, step, stale, done)
	local function slice(from)
		if stale() then
			return
		end
		local to = math.min(from + MATCH_CHUNK - 1, total)
		step(from, to)
		if to < total then
			vim.schedule(function()
				slice(to + 1)
			end)
		else
			done()
		end
	end
	vim.schedule(function()
		slice(1)
	end)
end

-- Equal scores are common: prefer short words, then the alphabet
local function better(a, b)
	if a.score ~= b.score then
		return a.score > b.score
	end
	if #a.word ~= #b.word then
		return #a.word < #b.word
	end
	return a.word:lower() < b.word:lower()
end

-- Keeps the best `size` unique words, sorted, in `top`
local function keep_best(top, size, candidate)
	if #top == size and not better(candidate, top[size]) then
		return
	end
	for _, kept in ipairs(top) do
		if kept.word == candidate.word then
			return
		end
	end
	local at = #top + 1
	while at > 1 and better(candidate, top[at - 1]) do
		at = at - 1
	end
	table.insert(top, at, candidate)
	top[size + 1] = nil
end

-- Every fuzzy match of a pattern contains its letters, so words without them are skipped.
-- Matches of a longer pattern are a subset of the matches of its prefix, so those are reused.
-- done(top, matched): the best max_items matches, and every matched word (unordered)
function source:_match(pattern, stale, done)
	local cache = self.cache
	local pool, masks, need
	if cache and #pattern >= #cache.pattern and pattern:sub(1, #cache.pattern) == cache.pattern then
		pool = cache.words
	else
		pool, masks, need = self.words, self.masks, letter_mask(pattern)
	end
	local size = self.opts.max_items
	local matcher = backends.get(self.opts.fuzzy_backend)
	local top, matched = {}, {}
	in_slices(
		#pool,
		function(from, to)
			local candidates = {}
			for i = from, to do
				local mask = masks and masks[i]
				if not masks or mask == nil or bit.band(mask, need) == need then
					candidates[#candidates + 1] = pool[i]
				end
			end
			for _, result in ipairs(matcher:filter(pattern, candidates, self.opts.fuzzy_extra_arg)) do
				matched[#matched + 1] = result[1]
				if size > 0 then
					keep_best(top, size, { word = result[1], score = result[3] })
				end
			end
		end,
		stale,
		function()
			done(top, matched)
		end
	)
end

function source.get_keyword_pattern()
	return [[\k\+]]
end

function source:complete(params, callback)
	local pattern = params.context.cursor_before_line:sub(params.offset)

	if #self.words == 0 or #pattern == 0 then
		callback({ items = {}, isIncomplete = true })
		return
	end

	self.generation = self.generation + 1
	local generation = self.generation
	local function stale()
		-- A newer keystroke already asked again
		if generation ~= self.generation then
			callback({ items = {}, isIncomplete = true })
			return true
		end
	end

	self:_match(pattern, stale, function(top, matched)
		local completions = {}
		for _, match in ipairs(top) do
			completions[#completions + 1] = {
				label = match.word,
				filterText = pattern,
				sortText = match.word,
				data = { score = match.score },
				dup = 0,
			}
		end
		self.cache = { pattern = pattern, words = matched }
		callback({ items = completions, isIncomplete = true })
	end)
end

source.update = function(self, opts)
	self.opts = vim.tbl_deep_extend('force', self.opts, opts or {})
	self.words = {}
	self.masks = {}
	self.cache = nil
	self:_load_dicts()
end

return source
