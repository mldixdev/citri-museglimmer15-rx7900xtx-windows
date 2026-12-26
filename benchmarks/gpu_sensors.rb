#!/usr/bin/env ruby
# Writes the graphics card's sensors once a second, as CSV, until it is stopped
# with Ctrl+C: clocks, power, temperatures, load and used memory, as AMD's
# driver gives them on Windows (ADL). It only reads.
#
#   ruby benchmarks/gpu_sensors.rb [FILE.csv]
#
# The numbers of the sensors are those of adl_defines.h in AMD's Display
# Library (https://github.com/GPUOpen-LibrariesAndSDKs/display-library).
require 'fiddle'
require 'time'

module GPUSensors
  SENSORS = {core_mhz: 1, memory_mhz: 2, core_load: 19, memory_load: 20, board_w: 73, edge_c: 8, hotspot_c: 27, memory_c: 9, fan_rpm: 14}.freeze
  MAX_SENSORS = 256 # ADL_PMLOG_MAX_SENSORS
  # AdapterInfo: two integers, 256 characters, four integers, two times 256
  # characters, two integers, three times 256 characters, an integer.
  ADAPTER, NAME, PRESENT = 1572, 280, 792
  POINTER, INT = Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT

  module_function

  def library = @library ||= Fiddle.dlopen('atiadlxx.dll')

  def call(name, *arguments)
    types = arguments.map { |argument| argument.is_a?(Integer) ? INT : POINTER }
    status = Fiddle::Function.new(library[name], types, INT).call(*arguments)
    raise "#{name} gives #{status}" unless status.zero?
  end

  def integer = "\0"*4

  # ADL's context and the index of the first Radeon RX 7900 XTX in it.
  def open
    @buffers = [] # what ADL asks for stays while this runs
    @allocate = Fiddle::Closure::BlockCaller.new(POINTER, [INT]) { |bytes| Fiddle::Pointer.malloc(bytes).tap { |buffer| @buffers << buffer } }
    pointer = "\0"*Fiddle::SIZEOF_VOIDP
    call('ADL2_Main_Control_Create', @allocate, 1, pointer)
    context = Fiddle::Pointer.new(pointer.unpack1('J'))
    count = integer
    call('ADL2_Adapter_NumberOfAdapters_Get', context, count)
    adapters = "\0"*(count.unpack1('l')*ADAPTER)
    call('ADL2_Adapter_AdapterInfo_Get', context, adapters, adapters.bytesize)
    found = (0...count.unpack1('l')).map { |i| adapters.byteslice(i*ADAPTER, ADAPTER) }.find { |adapter| adapter.byteslice(NAME, 256).unpack1('Z*').include?('7900 XTX') }
    raise 'there is no Radeon RX 7900 XTX' unless found
    [context, found.unpack1('l', offset: 4)]
  end

  # The value of each sensor (nil if the card does not have it) and the
  # memory that all programs use, in MiB.
  def read(context, adapter)
    data = "\0"*(4+8*MAX_SENSORS)
    call('ADL2_New_QueryPMLogData_Get', context, adapter, data)
    values = SENSORS.transform_values do |sensor|
      supported, value = data.unpack('l2', offset: 4+8*sensor)
      value unless supported.zero?
    end
    used = integer
    call('ADL2_Adapter_DedicatedVRAMUsage_Get', context, adapter, used)
    values.merge(vram_mib: used.unpack1('l'))
  end
end

if $PROGRAM_NAME == __FILE__
  context, adapter = GPUSensors.open
  output = ARGV.first ? File.open(ARGV.first, 'w') : $stdout
  output.puts "time,#{(GPUSensors::SENSORS.keys + [:vram_mib]).join(',')}"
  begin
    loop do
      output.puts "#{Time.now.iso8601(3)},#{GPUSensors.read(context, adapter).values.join(',')}"
      output.flush
      sleep 1
    end
  rescue Interrupt
    nil
  end
end
