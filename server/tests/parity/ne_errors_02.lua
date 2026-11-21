local t = {5, 2, 9, 1} table.sort(t, function(a, b) return a > b end) text(table.concat(t, " "))
