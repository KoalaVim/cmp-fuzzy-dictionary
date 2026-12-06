local backends = require('fuzzy_nvim.backends')
local uv = vim.uv or vim.loop
local bit = require('bit')

local MASK_CHUNK = 20000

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

-- Every fuzzy match of a pattern contains its letters, so skip words without them
function source:_candidates(pattern)
	-- Matches of a longer pattern are a subset of the matches of its prefix
	local cache = self.cache
	if cache and #pattern >= #cache.pattern and pattern:sub(1, #cache.pattern) == cache.pattern then
		return cache.words
	end
	local need = letter_mask(pattern)
	local words, masks = self.words, self.masks
	local candidates = {}
	for i = 1, #words do
		local mask = masks[i]
		if mask == nil or bit.band(mask, need) == need then
			candidates[#candidates + 1] = words[i]
		end
	end
	return candidates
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
	vim.schedule(function()
		-- A newer keystroke already asked again
		if generation ~= self.generation then
			callback({ items = {}, isIncomplete = true })
			return
		end

		local matcher = backends.get(self.opts.fuzzy_backend)
		local matches = matcher:filter(pattern, self:_candidates(pattern), self.opts.fuzzy_extra_arg)

		-- Sorted by score already: keep the best unique words
		local matched = {}
		local completions = {}
		local set = {}
		for _, result in ipairs(matches) do
			local word = result[1]
			matched[#matched + 1] = word
			if #completions < self.opts.max_items and set[word] == nil then
				set[word] = true
				completions[#completions + 1] = {
					label = word,
					filterText = pattern,
					sortText = word,
					data = { score = result[3] },
					dup = 0,
				}
			end
		end
		self.cache = { pattern = pattern, words = matched }

		callback({
			items = completions,
			isIncomplete = true,
		})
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
