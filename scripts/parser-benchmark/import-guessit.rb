# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

require 'yaml'
require 'json'
require 'date'
src = ARGV.fetch(0)
scope = ARGV.fetch(1, '--sample')
abort "Unknown benchmark scope: #{scope}" unless %w[--sample --full].include?(scope)
sections = scope == '--full' ? %w[movies episodes various] : %w[movies episodes]
input = sections.flat_map do |type|
  YAML.safe_load(File.read(File.join(src, "#{type}.yml")), permitted_classes: [Date]).map do |path, m|
    next unless path.is_a?(String) && m.is_a?(Hash) && m['title'].is_a?(String)
    next if path.start_with?('__') || path.include?('\\') || path.match?(/\A\/|[\x00-\x1f]/)
    file = File.basename(path)
    next unless file.match?(/\.(?:mkv|mp4|avi|mov|wmv|m4v|mpg|webm|ts)\z/i)
    if scope == '--sample'
      if type == 'movies'
        next unless m['year'].is_a?(Integer)
        next unless path.match?(/(?:\A|[. (_-])#{m['year']}(?![0-9])/)
      else
        next unless m['season'].is_a?(Integer) && m['episode'].is_a?(Integer)
        next unless file.match?(/[. _-](?:s[0-9]{1,2}e[0-9]{1,3}|[0-9]{1,2}x[0-9]{1,3})(?![0-9A-Za-z])/i)
      end
    end
    years = m['year'].is_a?(Integer) ? m['year'] : nil
    season = m['season'].is_a?(Integer) ? m['season'] : nil
    episodes = Array(m['episode'])
    next unless episodes.all? { |e| e.is_a?(Integer) }
    kind = m['type'] || { 'episodes' => 'episode', 'movies' => 'movie' }[type]
    { path: path, title: m['title'], year: years, season: season, episodes: episodes,
      air_date: m['date'].is_a?(Date) ? m['date'].iso8601 : nil, source: type, kind: kind }
  end.compact
end
puts JSON.pretty_generate(input.uniq { |r| r[:path] })
