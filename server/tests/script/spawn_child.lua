-- A child for spawn.lua. "lines N S": N lines, S seconds apart; "bulk N": N lines of 1000
-- bytes at once. Then one stderr line and exit code arg[4] (0 when absent).
local mode, n, s = arg[1], tonumber(arg[2]) or 1, tonumber(arg[3]) or 0
for i = 1, n do
  if mode == "bulk" then
    print(("%04d"):format(i) .. ("b"):rep(996))
  else
    time.sleep(s)
    print("line " .. i)
  end
end
io.stderr:write("child done\n")
os.exit(tonumber(arg[4]) or 0)
