# Decode only the installed Homebrew/core recipes selected via the copied dylibs.
require "digest"
require "json"
require "formula"

recipes = JSON.parse($stdin.read)
puts JSON.generate(recipes.to_h do |name, recipe|
  path = Pathname(recipe)
  contents = path.binread
  formula = Formulary.from_contents(name, path, contents.force_encoding("UTF-8"), from_metadata: true)
  [
    name,
    {
      pkg_version: formula.pkg_version.to_s,
      stable: formula.stable&.version&.to_s,
      revision: formula.revision,
      license: SPDX.license_expression_to_string(formula.license),
      source: formula.urls_hash.fetch("stable"),
      recipe_sha256: Digest::SHA256.hexdigest(contents),
    },
  ]
end)
