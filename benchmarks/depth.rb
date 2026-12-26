#!/usr/bin/env ruby
# Measures how fast a running server reads and writes as its context fills. At
# each depth it reads source code up to there, of which only the new part has
# to be read, and writes answers of up to 384 tokens at temperature 1: three
# questions, with two seeds each. It works with this server and with
# llama.cpp's.
#
#   ruby benchmarks/depth.rb [http://127.0.0.1:8080] [--depths 2000,26000] [--seeds 2] [--output FILE.json]
#   check.cmd speed --text FOLDER [...], in the package
#
# The text is llama.cpp's source, from the submodule deps/llama.cpp; --text DIR
# takes a folder's instead.
require 'json'
require 'net/http'
require 'optparse'
require 'time'
require 'uri'
require_relative '../checks/chat_server'

module Depth
  DEPTHS = [2_000, 26_000, 54_000, 118_000, 184_000].freeze
  LIMIT = 384
  # What a question and its answer take beside the text.
  ROOM = 1_000
  QUESTIONS = [
    'Explain in detail what the last file above does, function by function.',
    'Write a C++ program that tests the most important functions of the last file above. Only the code.',
    'Choose one of the classes or structures above and write it again in Python, complete, with a docstring for each method.'
  ].freeze

  module_function

  # What the command line asks for.
  def main(args)
    options = {depths: DEPTHS, seeds: 2}
    OptionParser.new do |o|
      o.banner = 'Usage: ruby benchmarks/depth.rb, or check.cmd speed, [http://127.0.0.1:8080] [options]'
      o.on('--depths LIST', Array, 'Tokens in the context, separated by commas') { |v| options[:depths] = v.map { |n| Integer(n) } }
      o.on('--seeds N', Integer, 'Answers to each question (default 2)') { |v| options[:seeds] = v }
      o.on('--text DIR', 'A folder with source code to read') { |v| options[:text] = v }
      o.on('--output FILE', 'Save everything as JSON') { |v| options[:output] = v }
    end.parse!(args)
    server = ChatServer.find(args.first || 'http://127.0.0.1:8080')
    text = self.text(options[:text])
    abort 'There is nothing to read: git submodule update --init, or --text DIR with a folder that has source code' if text.empty?
    size = server.context_size
    depths, others = options[:depths].partition { |wanted| size.nil? || wanted+ROOM <= size }
    warn "without #{others.join(', ')}: the server has a context of #{size} tokens" if others.any?
    result = {url: server.uri.to_s.chomp('/'), limit: LIMIT, seeds: options[:seeds], depths: []}
    puts 'tokens loaded   reads tokens/s   writes tokens/s (lowest-highest)   ms/round   tokens/round'
    measure(result[:url], text, depths, seeds: options[:seeds]) do |d|
      result[:depths] << d
      puts format('%13d   %14.0f   %15.1f (%5.1f-%5.1f)            %8.1f   %12.2f', d[:tokens], d[:read][:rate], d[:rate], d[:lowest], d[:highest], d[:round_ms], d[:tokens_per_round])
      $stdout.flush
    end
  rescue ArgumentError, OptionParser::ParseError, RuntimeError, SystemCallError, IOError, Timeout::Error => e
    abort e.message
  ensure # what was measured before an error, too
    File.write(options[:output], JSON.pretty_generate(result)) if options[:output] && result
  end

  # Source files, one after the other, each with its name.
  def text(dir)
    dir, folders = dir ? [dir, ['**']] : [File.expand_path('../deps/llama.cpp', __dir__), %w[src common tools/server]]
    files = folders.flat_map { |folder| Dir.glob("#{folder}/*.{c,cc,cpp,h,hpp,rb,py,js,ts,rs,go,java,cs}", base: dir).sort.map { |file| File.join(dir, file) } }.select { |file| File.file?(file) }
    files.map { |file| "=== #{File.basename(file)}\n#{File.read(file, encoding: 'UTF-8').scrub}\n" }.join
  end

  # All the tokens over all the time, which is what a long answer gets, and how
  # much the answers differ.
  def summary(answers)
    tokens, seconds, rounds = %i[tokens seconds rounds].map { |key| answers.sum { |answer| answer[key] } }
    rates = answers.map { |answer| answer[:tokens] / answer[:seconds] }
    mean = rates.sum / rates.size
    deviation = rates.size > 1 ? Math.sqrt(rates.sum { |rate| (rate-mean)**2 } / (rates.size-1)) : 0.0
    {rate: tokens / seconds, lowest: rates.min, highest: rates.max, deviation: deviation, round_ms: 1000*seconds / rounds, tokens_per_round: tokens.fdiv(rounds)}
  end

  # Gives each depth to the block, too, as soon as it is measured.
  def measure(url, text, depths, seeds:)
    talk, used, per_token = [], 0, 3.5
    results = depths.map do |wanted|
      # What was read is a turn of its own, so that it stays in the cache.
      total = (wanted*per_token).round
      raise ArgumentError, "the text has #{text.size} characters, too few for #{wanted} tokens: give a folder with more source code (--text)" if total > text.size
      talk += [{role: 'user', content: "#{text[used...total]}\n\nRead this. Questions follow."}, {role: 'assistant', content: 'I have read it.'}]
      used = total
      tokens, read = nil
      answers = QUESTIONS.flat_map.with_index do |question, i|
        (1..seeds).map do |seed|
          from = Time.now
          reply = ask(url, talk + [{role: 'user', content: question}], seed)
          timings = reply.fetch('timings')
          tokens ||= reply.dig('usage', 'prompt_tokens')
          read ||= {tokens: timings['prompt_n'], seconds: timings['prompt_ms'] / 1000, rate: 1000.0*timings['prompt_n'] / timings['prompt_ms'], cached: timings['cache_n']}
          # The first token comes with the reading. A round gives one token more than it accepts of the draft.
          written = timings['predicted_n'] - 1
          {question: i+1, seed: seed, tokens: written, seconds: timings['predicted_ms'] / 1000, rounds: written - timings['draft_n_accepted'].to_i,
           drafted: timings['draft_n'].to_i, accepted: timings['draft_n_accepted'].to_i, from: from.iso8601(3), to: Time.now.iso8601(3)}
        end
      end
      per_token = used.fdiv(tokens)
      {wanted: wanted, tokens: tokens, read: read, **summary(answers), answers: answers}.tap { |depth| yield depth if block_given? }
    end
    {url: url, limit: LIMIT, seeds: seeds, depths: results}
  end

  def ask(url, messages, seed)
    uri = URI("#{url}/v1/chat/completions")
    request = Net::HTTP::Post.new(uri, 'content-type' => 'application/json')
    request.body = JSON.generate(model: 'default', messages: messages, max_tokens: LIMIT, temperature: 1.0, top_p: 0.95, top_k: 64, min_p: 0.0, seed: seed,
                                 reasoning_effort: 'low', chat_template_kwargs: {reasoning_effort: 'low'}, cache_prompt: true)
    reply = Net::HTTP.start(uri.host, uri.port, read_timeout: 3600) { |http| http.request(request) }
    raise "the server answers #{reply.code}: #{reply.body.gsub(/\s+/, ' ')[0, 200]}" unless reply.is_a?(Net::HTTPSuccess)
    JSON.parse(reply.body)
  end
end

Depth.main(ARGV) if $PROGRAM_NAME == __FILE__
