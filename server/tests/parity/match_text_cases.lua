
local F=function(k,v) return '<'..k..(v or '')..'>' end
local cases={
{'find','hello world','o'},{'find','hello','l+'},{'find','hello','xyz'},{'find','hello','(l)(l)'},
{'find','hello','()ll()'},{'find','hello','^h'},{'find','hello','^e'},{'find','hello','o$'},
{'find','hello','',10},{'find','hello','',6},{'find','hello','',3},{'find','hello','l',-2},{'find','',''},
{'find','abc','%a*'},{'find','bc','a*'},{'find','caf\xc3\xa9','%a+'},{'find','\xff\xfeabc','abc'},{'find','\xff\xfeabc','%a+'},
{'find','THE (quick) fox','%f[%a]%a+',5},{'find','x(a(b)c)y','%b()'},{'find','hello hello','(h%a+) %1'},
{'find','[x]','[%]]'},{'find','a-b','[a-]'},{'find','x^y','%^'},{'find','aaab','a-b'},{'find','aaa','a-'},
{'find','key = val','(%w+)%s*=%s*(%w+)'},{'find','a+b','+'},{'find','f(x)','%('},
{'match','  trim  ','^%s*(.-)%s*$'},{'match','2024-01-02','(%d+)-(%d+)-(%d+)'},{'match','abc','()b()'},
{'match','abc','x'},{'match','abc',''},{'match','abc','.-'},{'match','\tx','%c'},{'match','caf\xc3\xa9','%a+'},
{'match','\xc3\xa9','.'},{'match','a1_','%w+'},{'match','a,b','%p'},{'match','AbC','%u+'},{'match','ff0G','%x+'},
{'match','x','%g'},{'match','x','[%'},{'match','x','(x'},{'match','x','x)'},{'match','x','%1'},{'match','x','%q'},
{'match','\xff','.'},{'match','\xffa','a'},{'match','a\xff','%a+'},{'match','  x','^%s*$'},{'match','',' *'},
{'gmatch','a=1, b=2','(%w+)=(%w+)'},{'gmatch','one two  three','%a+'},{'gmatch','abc',''},{'gmatch','abc','%a*'},
{'gmatch','a,b,,c','([^,]*)'},{'gmatch','^a^a','^a'},{'gmatch','hello','^h'},{'gmatch','\xffab','%a'},
{'gmatch','\xc3\xa9 \xc3\xbc','%a+'},{'gmatch','l1\nl2\n','[^\n]+'},{'gmatch','k=v','(%w)()'},
{'gsub','hello world','o','0'},{'gsub','hello world','(o)','[%1]'},{'gsub','hello','l','%0%0'},
{'gsub','hello','','-'},{'gsub','abc','%w*','x'},{'gsub','hello world','%w+','%0 %0',1},{'gsub','abc','^a','X'},
{'gsub','aaa','^a','X'},{'gsub','a.b','%.','%%'},{'gsub','abc','b','%2'},{'gsub','abc','x','%2'},
{'gsub','abc','b','%'},{'gsub','hello','(l)(l)','%2%1'},{'gsub','x=1,y=2','(%w)=(%d)','%2=%1'},
{'gsub','abc','()','.'},{'gsub','\xff\xfe','\xff','y'},{'gsub','caf\xc3\xa9','\xc3\xa9','e'},{'gsub','abc','.','%0',0},
{'gsub','abc','.','%0',-1},{'gsub','a b','%s','%1'},{'gsub','  x  ','^%s+',''},{'gsub','x  ','%s+$',''},
{'gsub','hello world','o',{o='0'}},{'gsub','hello world','%w+',{hello='HI'}},{'gsub','x=1,y=2','(%w)=(%d)',F},
{'gsub','abc','%w',F},{'gsub','abc','',F},{'gsub','path/to/file.txt','[^/]+$',''},{'gsub','a,b;c','[,;]',' '},
{'find','THE (quick) fox','%f[%a]%a+'},{'match','f(a(b)c) x','%b()'},{'match','[[x]]','%b[]'},{'match','abab','(ab)%1'},
{'match','abcabc','(a(b)c)%1'},{'match','xy','()x()y()'},{'find','xy','()y'},{'gsub','hello','()l','%1'},
{'gsub','abc','()',F},{'gmatch','abc','()'},{'match','THE END','%f[%u]%u+$'},{'gsub','the cat','%f[%w]%w+',string.upper},
{'match','x','%b'},{'match','x','%bx'},{'match','x','%f'},{'match','x','%fx'},{'match','aa','(a)%2'},{'match','a','%0'},
{'gsub','abc','(b','x'},{'gsub','abc','(b','%1'},{'find','abc','(b'},{'match','a]','[]]'},{'match','a]','[^]]+'},
{'match','x-','[a-]+'},{'match','-a','[-a]+'},{'match','a^','[%^a]+'},{'match','z','[a-%%]'},{'match','%','[%%]'},
{'gmatch','a1b2c3','%a()',3},{'gmatch','aaa','a',-1},{'gmatch','abc','.',10},{'match','abc','^(a)'},{'gsub','abc','^','>'},
{'gsub','abc','$','<'},{'gsub','aaa','a*','-'},{'gsub','abc','b*','-'},{'gmatch','abc','b*'},{'gsub','','','x'},
{'match','caf\xe9 cr\xe8me','(%a+) (%a+)'},{'match','caf\xe9','[\xe0-\xff]'},{'gsub','na\xefve','[\x80-\xff]','?'},
{'find','\xe9t\xe9','t'},{'gmatch','\xff\xfe\xfd','.'},{'match','\xc3(\xa9','\xc3%('},{'gsub','\xff\x00\xff','%z','0'},
{'gsub','a\0b','\0','0'},{'match','a\0b','%c'},{'find','\xef\xbb\xbfhello','^\xef\xbb\xbf'},{'match','x\xa0y','%s'},
{'match','\xe9','%l'},{'match','\xc9','%u'},{'match','\x85','%s'},{'match','\x7f','%c'},{'match','\x80','%g'},
{'match','AbC','%U+'},{'match','a1 b','%W'},{'match','  x','%S'},{'match','x','%D'},{'match','.','%P'},{'match','a','%A'},
{'find',string.rep('a',300),string.rep('a?',300)..string.rep('a',300)},{'match',string.rep('(',10),string.rep('%(',10)},
{'match','x',string.rep('(',33)..'x'..string.rep(')',33)},{'match','x',string.rep('(',32)..'x'..string.rep(')',32)},
{'find','abc','b',-1},{'find','abc','b',-10},{'find','abc','b',100},{'find','abc','',4},{'find','abc','',5},
{'match',123,'%d'},{'gsub','abc','b',false},{'gsub','abc','b',{b=false}},{'gsub','abc','b',{b=1.5}},
}
local function esc(v)
  if type(v)=='table' or type(v)=='function' then return type(v) end
  if type(v)~='string' then return tostring(v) end
  local o={}
  for i=1,#v do local b=string.byte(v,i); o[#o+1]=(b>=32 and b<127) and string.char(b) or ('\\x'..string.format('%02x',b)) end
  return '"'..table.concat(o)..'"'
end
local function pack(ok,...)
  if not ok then return 'ERR '..esc(tostring((...))) end
  local o={}
  for i=1,select('#',...) do o[#o+1]=esc((select(i,...))) end
  return table.concat(o,', ')
end
local out={}
for i,c in ipairs(cases) do
  local r
  if c[1]=='gmatch' then
    r=pack(pcall(function()
      local all={}
      for a,b in string.gmatch(c[2],c[3]) do all[#all+1]=esc(a)..(b~=nil and ('|'..esc(b)) or ''); if #all>20 then break end end
      return table.concat(all,' ')
    end))
  else
    r=pack(pcall(string[c[1]],c[2],c[3],c[4],c[5]))
  end
  out[#out+1]=c[1]..'('..esc(c[2])..', '..esc(c[3])..(c[4]~=nil and (', '..esc(c[4])) or '')..(c[5]~=nil and (', '..esc(c[5])) or '')..') -> '..r
end
return table.concat(out,'\n')
