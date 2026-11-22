# A small task board: ordinary Ruby, written for the syntax corpus.
# It uses modules, classes, blocks, symbols, heredocs and both comment styles.

require "json"

module Corpus
  VERSION = "1.6.0"
  MAX_TASKS = 1_024
  MASK = 0xdeadbeef
  BITS = 0b1010_1010
  OCTAL = 0o755

  # How urgent a task is.
  class Priority
    LEVELS = { low: 0, normal: 1, high: 2 }.freeze

    attr_reader :name

    def initialize(name)
      @name = name.to_sym
      raise ArgumentError, "unknown priority: #{name}" unless LEVELS.key?(@name)
    end

    def weight
      LEVELS.fetch(@name)
    end

    def to_s
      @name.to_s
    end

    def self.parse(text)
      new(text.downcase)
    rescue ArgumentError
      nil
    end
  end

  # A unit of work with labels and an optional owner.
  class Task
    attr_accessor :title, :owner
    attr_reader :id, :priority, :labels

    def initialize(id:, title:, priority: Priority.new(:normal), labels: [])
      @id = id
      @title = title
      @priority = priority
      @labels = labels
      @done = false
      @owner = nil
    end

    def done?
      @done
    end

    def open?
      !done?
    end

    def assign(who)
      @owner = who
      self
    end

    def describe
      "#{id} #{title} (#{priority})"
    end
  end

  # A store keeps tasks in insertion order and refuses to grow past the cap.
  class MemoryStore
    include Enumerable

    def initialize
      @tasks = []
      @next_id = 1
    end

    def add(title, priority: Priority.new(:normal))
      raise "board is full" if @tasks.size >= MAX_TASKS

      id = @next_id
      @next_id += 1
      @tasks << Task.new(id: id, title: title.strip, priority: priority)
      id
    end

    def open_count
      count(&:open?)
    end

    def each(&block)
      @tasks.each(&block)
    end
  end
end

=begin
A block comment spans lines and may hold "quotes" and a \ backslash.
It ends with the line below.
=end

store = Corpus::MemoryStore.new
urgent = store.add("fix the \"urgent\" bug\n", priority: Corpus::Priority.new(:high))
store.add("write docs\twith tabs", priority: Corpus::Priority.new(:low))
store.add('ship it')

raw = <<~TEXT
  a heredoc keeps #{urgent} and "quotes"
  across lines
TEXT

words = %w[core docs build]
count = 3 + 4 * 5 - 2**3
ratio = 1.5e-3
letter = "x"
nothing = nil
pattern = /\A[a-z]+\z/

words.each_with_index do |word, index|
  next if index == 1

  puts "#{index}: #{word.upcase}"
end

case store.open_count
when 0 then puts "empty"
when 1..2 then puts "a few"
else puts "many"
end

unless nothing
  puts "unset"
end

begin
  task = store.first
  raise ArgumentError, "missing task" unless task

  puts task.assign("ada").describe
  priority = Corpus::Priority.parse("HIGH")
  puts priority.weight if priority
rescue ArgumentError => err
  warn "board error: #{err.message}"
ensure
  puts "#{Corpus::VERSION} mask=#{Corpus::MASK} bits=#{Corpus::BITS} oct=#{Corpus::OCTAL}"
  puts "#{raw} ratio=#{ratio} letter=#{letter} pattern=#{pattern.source}"
  puts JSON.generate(tasks: store.map(&:describe))
end
