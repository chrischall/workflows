#!/usr/bin/env ruby
# Renders every repo's stubs from fleet.json and asserts they are not just
# parseable but STRUCTURALLY right.
#
# CI already parses templates with __PLACEHOLDER__ -> "x". That check is
# synthetic: it never sees a real fleet.json value, so it cannot catch a
# placeholder that renders wrong for a particular repo's config, and it cannot
# catch a value landing in the wrong place. Both have happened. A skill-path
# pin rendered outside the `with:` block still parses — YAML does not care —
# and the only thing standing between that and a broken release was a human
# reading a diff.
#
# Usage: ruby scripts/validate-render.rb
require 'yaml'
require 'json'
require 'tmpdir'
require 'open3'

HERE  = File.expand_path('..', __dir__)
fleet = JSON.parse(File.read(File.join(HERE, 'fleet.json')))
defaults = fleet['defaults']
repos = fleet['repos']
entries = repos.is_a?(Hash) ? repos.map { |k, v| [k, v] } : repos.map { |e| [e['repo'], e] }

# Mirrors rollout.sh's jq `($r[$key] // .defaults[$key] // "")` EXACTLY.
# jq's `//` falls back only on null (or false) — an explicit "" in a repo entry
# is a value and wins. Treating "" as absent here would make this validator
# expect the default while rollout.sh rendered empty, i.e. a RENDER VALIDATION
# FAILED for a fleet.json that is perfectly correct. Two implementations of one
# lookup have to agree on the edge, or the checker becomes the thing that lies.
def cfg(entry, defaults, key)
  v = entry[key]
  v.nil? ? defaults[key].to_s : v.to_s
end

failures = []
checked  = 0

entries.each do |repo, entry|
  Dir.mktmpdir do |dir|
    out, status = Open3.capture2e('bash', File.join(HERE, 'scripts/rollout.sh'), repo, '--render', dir)
    unless status.success?
      failures << "#{repo}: render failed\n#{out.lines.last(3).join}"
      next
    end

    # `**/*` and dotfile-prefixed directories: the stage is repo-shaped now, so
    # the workflow stubs sit under .github/workflows/ and the repo-config stubs
    # under .github/ and the root. A flat '*.yml' glob silently checked NOTHING
    # once the layout changed — the validator would have gone green on an
    # entirely unrendered fleet.
    Dir.glob(File.join(dir, '**', '*'), File::FNM_DOTMATCH).select { |f| File.file?(f) }.sort.each do |f|
      rel  = f.sub(%r{\A#{Regexp.escape(dir)}/}, '')
      name = File.basename(f)
      src  = File.read(f)
      checked += 1

      # 1. A placeholder that survived rendering means a template gained a token
      #    nothing wires up — it would ship literally into a consumer repo.
      if (left = src.scan(/__[A-Z_]+__/).uniq).any?
        failures << "#{repo}/#{rel}: unrendered placeholder(s) #{left.join(', ')}"
        next
      end

      # release-please-config.json is JSON, and its failure mode is quiet:
      # release-please skips a repo whose config does not parse rather than
      # failing, so a malformed render would show up as a repo that simply
      # stops cutting releases.
      if name.end_with?('.json')
        begin
          cfgdoc = JSON.parse(src)
        rescue => e
          failures << "#{repo}/#{rel}: does not parse as JSON — #{e.message.lines.first.strip}"
          next
        end

        if name == 'release-please-config.json'
          pkg = cfgdoc.dig('packages', '.') || {}
          want_name = cfg(entry, defaults, 'package_name')
          if pkg['package-name'].to_s != want_name
            failures << "#{repo}/#{rel}: package-name #{pkg['package-name'].inspect} != fleet.json #{want_name.inspect}"
          end
          # The release policy is the reason this file is templated at all: 8
          # repos had drifted to no changelog-sections whatsoever, which makes
          # every commit type invisible to the changelog.
          types  = (pkg['changelog-sections'] || []).map { |x| x['type'] }
          hidden = (pkg['changelog-sections'] || []).select { |x| x['hidden'] }.map { |x| x['type'] }
          missing = %w[feat fix perf revert refactor docs test build ci chore] - types
          failures << "#{repo}/#{rel}: changelog-sections missing #{missing.join(', ')}" if missing.any?
          wrong = %w[ci chore test build] - hidden
          failures << "#{repo}/#{rel}: #{wrong.join(', ')} must be hidden from the changelog" if wrong.any?
          leaked = %w[feat fix] & hidden
          failures << "#{repo}/#{rel}: #{leaked.join(', ')} must NOT be hidden" if leaked.any?
          # Every version file fleet.json records has to actually land in the
          # list; a dropped one means release-please stops stamping it and the
          # published version silently disagrees with the tag.
          extra = (pkg['extra-files'] || []).select { |x| x.is_a?(String) }
          cfg(entry, defaults, 'version_files').split(',').reject(&:empty?).each do |vf|
            failures << "#{repo}/#{rel}: version file #{vf.inspect} missing from extra-files" unless extra.include?(vf)
          end
        end
        next
      end

      begin
        doc = YAML.load(src)
      rescue => e
        failures << "#{repo}/#{rel}: does not parse — #{e.message.lines.first.strip}"
        next
      end

      # 2. Psych parses the `on:` key as boolean true (YAML 1.1). Accept either.
      #    Only WORKFLOW stubs have on:/jobs: — .github/dependabot.yml and
      #    .github/release.yml are plain config and must be exempted, or every
      #    repo fails on two files that are perfectly correct.
      if rel.start_with?('.github/workflows/')
        unless doc.is_a?(Hash) && (doc.key?('on') || doc.key?(true)) && doc.key?('jobs')
          failures << "#{repo}/#{rel}: missing `on:` or `jobs:`"
          next
        end
      end

      case name
      when 'release-please.yml'
        want  = cfg(entry, defaults, 'skill_path')
        steps = doc.dig('jobs', 'publish', 'steps') || []
        # The pin must live INSIDE a step's `with:` — the failure that started
        # this check was a pin sitting at column 0, structurally outside it.
        got = steps.map { |s| s.is_a?(Hash) ? s.dig('with', 'skill-path') : nil }.compact
        if want.empty?
          bad = got.reject { |g| g.nil? || g.to_s.strip.empty? }
          failures << "#{repo}/#{rel}: skill-path #{bad.inspect} rendered but fleet.json records none" if bad.any?
        elsif !got.map(&:to_s).include?(want)
          failures << "#{repo}/#{rel}: skill-path not inside a step's with: — wanted #{want.inspect}, found #{got.inspect}"
        end
        if cfg(entry, defaults, 'release') == 'library'
          # The npm Trusted Publisher refuses OIDC from an environment it does
          # not name, so the environment must be exactly fleet.json's — absent
          # when it records none.
          env  = cfg(entry, defaults, 'publish_environment')
          have = doc.dig('jobs', 'publish', 'environment')
          failures << "#{repo}/#{rel}: environment #{have.inspect} != fleet.json #{env.inspect}" unless have.to_s == env && (env.empty? ? !src.match?(/^\s*environment:/) : true)
          mp = steps.find { |st| st.is_a?(Hash) && st['uses'].to_s.include?('mcp-publish') } || {}
          w  = mp['with'] || {}
          failures << "#{repo}/#{rel}: library publish does not wait for npm" unless w['wait-for-npm'] == 'true'
          failures << "#{repo}/#{rel}: test-command #{w['test-command'].inspect} != fleet.json" unless w['test-command'].to_s == cfg(entry, defaults, 'test_command')
        end

      when 'ci.yml'
        if cfg(entry, defaults, 'ci') == 'swift'
          # The rendered Swift CI. Its two per-repo values must land where the
          # runner reads them, and the gate must bracket every real step.
          job = doc.dig('jobs', 'ci') || {}
          want = cfg(entry, defaults, 'swift_timeout')
          failures << "#{repo}/#{rel}: timeout-minutes #{job['timeout-minutes'].inspect} != fleet.json #{want.inspect}" unless job['timeout-minutes'].to_s == want
          steps = job['steps'] || []
          failures << "#{repo}/#{rel}: arm-gate is not the first step" unless steps.first.to_h['uses'].to_s.include?('/arm-gate@')
          failures << "#{repo}/#{rel}: report-ci-gated is not the last step" unless steps.last.to_h['uses'].to_s.include?('/report-ci-gated@')
          lint = cfg(entry, defaults, 'swift_lint_command')
          got  = steps.select { |st| st['name'] == 'SwiftFormat lint' }.map { |st| st['run'].to_s }
          if lint.empty?
            failures << "#{repo}/#{rel}: renders a lint step but fleet.json records no swift_lint_command" unless got.empty?
          elsif got != [lint]
            failures << "#{repo}/#{rel}: lint #{got.inspect} != fleet.json #{lint.inspect}"
          end
        else
          want = cfg(entry, defaults, 'test_command')
          got  = doc.dig('jobs', 'ci', 'with', 'test-command').to_s
          failures << "#{repo}/#{rel}: test-command #{got.inspect} != fleet.json #{want.inspect}" unless got == want
        end

      when 'pr-auto-review.yml'
        want = cfg(entry, defaults, 'rereview_on_push')
        got  = doc.dig('jobs', 'review', 'with', 'rereview_on_push')
        if want.empty?
          # Assert on the SOURCE, not just the parsed doc. A bare
          # `rereview_on_push:` left behind by a broken drop-line rule parses
          # to nil, so a `got.nil?` check alone would pass while every repo
          # shipped a line meaning "explicitly null" instead of "unset".
          if src =~ /^\s*rereview_on_push:/
            failures << "#{repo}/#{rel}: renders a rereview_on_push line but fleet.json records none"
          end
        elsif got.to_s != want
          failures << "#{repo}/#{rel}: rereview_on_push #{got.inspect} != fleet.json #{want.inspect} (must sit inside the review job's with:)"
        end

      when 'dependabot.yml'
        # The vitest split deadlock, pinned. @vitest/coverage-v8 must be listed
        # by EXACT name: dependabot scores group patterns by specificity and
        # the wildcard "@vitest/*" (94) loses the package to the pattern-less
        # dev-dependencies group (500), which on a major cannot take it either
        # — so it escapes into its own PR and the peer-locked pair deadlocks on
        # ERESOLVE. The exact name scores 1000 and nothing outbids it.
        eco = (doc['updates'] || []).map { |u| u['package-ecosystem'] }
        unless eco.include?('github-actions')
          failures << "#{repo}/#{rel}: no github-actions ecosystem — pinned action versions would stop moving"
        end
        # EVERY npm entry, not the first: dependabot_extra (#307) puts several
        # in one file, and a subdirectory app deadlocks on the vitest pair
        # exactly as a root one does.
        dirs = ->(u) { Array(u['directories'] || u['directory']) }
        (doc['updates'] || []).select { |u| u['package-ecosystem'] == 'npm' }.each do |npm|
          pats = npm.dig('groups', 'vitest', 'patterns') || []
          unless pats.include?('@vitest/coverage-v8')
            failures << "#{repo}/#{rel}: npm #{dirs.(npm).inspect}: vitest group does not pin @vitest/coverage-v8 by exact name"
          end
        end
        # Grouping. Every entry batches its majors and its security
        # fixes: an entry without them opens one PR per major and one per
        # advisory, which is how curtaincall's first run opened 11 PRs.
        # Only `security` may carry applies-to — a version group that did
        # would swallow advisories into a PR full of unrelated majors.
        majors = { 'npm' => %w[production-majors dev-majors], 'gradle' => %w[majors],
                   'github-actions' => %w[actions-majors], 'swift' => %w[majors], 'uv' => %w[majors] }
        (doc['updates'] || []).each do |u|
          at = "#{repo}/#{rel}: #{u['package-ecosystem']} #{dirs.(u).inspect}"
          failures << "#{at}: has both directory and directories" if u.key?('directory') && u.key?('directories')
          groups = u['groups'] || {}
          sec = groups['security']
          unless sec && sec['applies-to'] == 'security-updates' && sec['patterns'] == ['*']
            failures << "#{at}: no `security` group (applies-to: security-updates, patterns: [\"*\"])"
          end
          groups.each do |n, g|
            failures << "#{at}: version group #{n} sets applies-to" if n != 'security' && g.is_a?(Hash) && g.key?('applies-to')
          end
          (majors[u['package-ecosystem']] || []).each do |n|
            failures << "#{at}: no #{n} group for major updates" unless groups.dig(n, 'update-types') == ['major']
          end
          failures << "#{at}: carries a cooldown" if u.key?('cooldown')
        end
        # Every directory fleet.json asks for must actually be watched. A dropped
        # one is invisible: the config stays valid and dependabot simply never
        # looks there — which is how allotmint's /web sat on a critical `next`.
        # And each ecosystem must be ONE entry: groups never span entries, so a
        # second entry for the same ecosystem re-sends every shared major.
        eco_counts = (doc['updates'] || []).map { |u| u['package-ecosystem'] }.group_by(&:itself).transform_values(&:size)
        eco_counts.each { |e, c| failures << "#{repo}/#{rel}: #{c} #{e} entries — extras must merge into one `directories:` entry" if c > 1 }
        have = (doc['updates'] || []).flat_map { |u| dirs.(u).map { |d| "#{u['package-ecosystem']}:#{d}" } }
        cfg(entry, defaults, 'dependabot_extra').split(',').map(&:strip).reject(&:empty?).each do |want|
          failures << "#{repo}/#{rel}: dependabot_extra #{want.inspect} has no update entry" unless have.include?(want)
        end
        # And every extra hold must actually sit on its entry. A lost one is
        # invisible too: the config stays valid and dependabot goes back to
        # proposing the major the hold exists to stop.
        cfg(entry, defaults, 'dependabot_extra_ignore').split(',').map(&:strip).reject(&:empty?).each do |spec|
          eco = spec.split(':', 2).first
          u = (doc['updates'] || []).find { |x| x['package-ecosystem'] == eco }
          failures << "#{repo}/#{rel}: dependabot_extra_ignore #{spec.inspect} rendered no ignore: on the #{eco} entry" unless u && !(u['ignore'] || []).empty?
        end

      when 'claude.yml'
        uses = doc.dig('jobs', 'claude', 'uses').to_s
        unless uses.include?('reusable-claude.yml')
          failures << "#{repo}/#{rel}: job does not call reusable-claude.yml (got #{uses.inspect})"
        end
      end
    end
  end
end

if failures.empty?
  puts "rendered OK — #{checked} files across #{entries.size} repos"
else
  warn "RENDER VALIDATION FAILED (#{failures.size})"
  failures.each { |f| warn "  - #{f}" }
  exit 1
end
