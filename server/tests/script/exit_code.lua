-- os.exit gives the process its exit code; the open files are written first.
io.write("before exit")
os.exit(3)
print("not reached")
