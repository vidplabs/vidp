# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

require 'yaml'
require 'json'
require 'date'
src = ARGV[0]
input = %w[movies episodes].flat_map do |type|
  YAML.safe_load(File.read(File.join(src, "#{type}.yml")), permitted_classes: [Date]).map do |path, m|
    next unless path.is_a?(String) && m.is_a?(Hash) && m['title'].is_a?(String)
    next if path.start_with?('__') || path.include?('\\') || path.match?(/\A\/|[\x00-\x1f]/)
    file = File.basename(path)
    next unless file.match?(/\.(?:mkv|mp4|avi|mov|wmv|m4v|mpg|webm|ts)\z/i)
    if type == 'movies'
      next unless m['year'].is_a?(Integer)
      next unless path.match?(/(?:\A|[. (_-])#{m['year']}(?![0-9])/)
    else
      next unless m['season'].is_a?(Integer) && m['episode'].is_a?(Integer)
      next unless file.match?(/[. _-](?:s[0-9]{1,2}e[0-9]{1,3}|[0-9]{1,2}x[0-9]{1,3})(?![0-9A-Za-z])/i)
    end
    { path: path, title: m['title'], year: m['year'], season: m['season'], episode: m['episode'] }
  end.compact
end
puts JSON.pretty_generate(input.uniq { |r| r[:path] })
