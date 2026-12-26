# What check.cmd of the package runs. It is loaded, and not a program: on
# Windows, Ruby takes a program's name in the PC's code page, which may lack
# letters of the folder's name.
def run_check(args)
  case args.first
  when 'soak'
    require_relative 'soak'
    Soak.main(args.drop(1))
  when 'speed'
    require_relative '../benchmarks/depth'
    Depth.main(args.drop(1))
  else
    require_relative 'server'
    Checks.main(args)
  end
end
