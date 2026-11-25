local jutil = require 'jit.util'

-- Describes a prototype as JSON, using the same field names as undump.
local function dump(fn)
	local info = jutil.funcinfo(fn)
	local lines = {}
	-- pc 0 is the function header, which is not an active line.
	for pc = 1, info.bytecodes - 1 do
		lines[pc] = jutil.funcinfo(fn, pc).currentline
	end
	local protos = {}
	for i = -1, -info.gcconsts, -1 do
		local k = jutil.funck(fn, i)
		if type(k) == "proto" then
			protos[#protos + 1] = dump(k)
		end
	end
	return string.format('{"linedefined":%d,"lastlinedefined":%d,"lineinfo":[%s],"sizep":%d,"p":[%s]}',
		info.linedefined,
		-- rdebug.getinfo reports 0 for the main chunk, see rdebug_visitor.cpp.
		info.linedefined == 0 and 0 or info.lastlinedefined,
		table.concat(lines, ","),
		#protos,
		table.concat(protos, ",")
	)
end

return dump(assert(loadstring(...)))
