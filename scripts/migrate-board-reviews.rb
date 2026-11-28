#!/usr/bin/env ruby
# Copy legacy review requests from a committed project-assets snapshot.
require "date"
require "digest"
require "fileutils"
require "open3"
require "optparse"
require "pathname"
require "tmpdir"
require "uri"
require "yaml"

def git(repo, *args)
  output, status = Open3.capture2("git", "-C", repo, *args, binmode: true)
  abort "git #{args.first} failed in #{repo}" unless status.success?
  output
end

def tree(repo, revision, *paths, sizes: false)
  flags = sizes ? "-rlz" : "-rz"
  git(repo, "ls-tree", flags, revision, "--", *paths).split("\0").to_h do |entry|
    metadata, path = entry.split("\t", 2)
    mode, kind, oid, size = metadata.split
    [path, [mode, kind, oid, size && Integer(size)]]
  end
end

def digest_file(path, format)
  digest = format == "sha256" ? Digest::SHA256.new : Digest::SHA1.new
  File.open(path, "rb") do |file|
    digest.update("blob #{file.size}\0")
    digest.update(file.read(64 * 1024)) until file.eof?
  end
  digest.hexdigest
end

def asset_fields(value)
  case value
  when Hash
    value.flat_map do |key, field|
      %w[file preview image].include?(key) && field.is_a?(String) ? [field] : asset_fields(field)
    end
  when Array then value.flat_map { |field| asset_fields(field) }
  else []
  end
end

def validate_manifest(markdown, files)
  frontmatter, notes = markdown.match(/\A---\r?\n(.*?)^---[ \t]*(?:\r?\n|\z)(.*)/m)&.captures
  return ["review.md has no YAML frontmatter"] unless frontmatter

  data = YAML.safe_load(frontmatter, permitted_classes: [Date, Time])
  return ["review.md frontmatter must be a mapping"] unless data.is_a?(Hash)

  links = notes.scan(/\]\(\s*(?:<([^>]+)>|([^\s)]+))/).map { |angle, plain| angle || plain }
  links = links.reject { |path| path.match?(/\A(?:#|[a-z][a-z0-9+.\-]*:)/i) }
               .map { |path| URI::DEFAULT_PARSER.unescape(path.split(/[?#]/, 2).first) }
  (asset_fields(data) + links).uniq.map do |path|
    normalized = Pathname.new(path).cleanpath.to_s
    "asset link does not resolve inside the request: #{path}" unless files.key?(normalized)
  end.compact
rescue Psych::Exception, ArgumentError => error
  ["invalid review.md: #{error.message}"]
end

def copy_request(source, target, files, format)
  parent = File.dirname(target)
  FileUtils.mkdir_p(parent)
  Dir.mktmpdir(".review-migration-", parent) do |temp|
    staged = File.join(temp, "request")
    FileUtils.mkdir(staged)
    files.each do |relative, (mode, _, oid, _)|
      path = File.join(staged, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, "wb") do |output|
        raise "cannot read #{oid}" unless system("git", "-C", source, "cat-file", "blob", oid, out: output)
      end
      raise "verification failed: #{relative}" unless digest_file(path, format) == oid
      File.chmod(mode == "100755" ? 0o755 : 0o644, path)
    end
    raise "destination appeared during migration: #{target}" if File.exist?(target) || File.symlink?(target)
    File.rename(staged, target)
  end
end

apply = false
ref = "HEAD"
projects = []
mappings = {}
parser = OptionParser.new do |options|
  options.banner = "Usage: ruby scripts/migrate-board-reviews.rb [--apply] [--ref REF] [--project NAME] [--map OLD=BOARD] PROJECT_ASSETS TASKS_CHECKOUT"
  options.on("--apply", "Copy missing requests, preserving their paths and verifying each blob") { apply = true }
  options.on("--ref REF", "Read legacy files from this committed ref (default HEAD)") { |value| ref = value }
  options.on("--project NAME", "Select a source project; can be repeated") { |value| projects << value }
  options.on("--map OLD=BOARD", "Map a renamed project to its board; can be repeated") do |value|
    old, board = value.split("=", 2)
    abort "Expected --map OLD=BOARD" unless [old, board].all? { |name| name && name.match?(/\A[^\/\\]+\z/) && !%w[. ..].include?(name) }
    mappings[old] = board
  end
  options.on("-h", "--help") { puts options; exit }
end
begin
  parser.parse!
rescue OptionParser::ParseError => error
  abort "#{error.message}\n#{parser}"
end
abort parser.to_s unless ARGV.length == 2
source, destination = ARGV.map { |path| File.realpath(File.expand_path(path)) }
abort "Use distinct repository roots" if source == destination ||
  [source, destination].any? { |path| git(path, "rev-parse", "--show-toplevel").strip != path }
ref = git(source, "rev-parse", "--verify", "--end-of-options", "#{ref}^{tree}").strip
format = git(source, "rev-parse", "--show-object-format").strip
abort "Repositories must use the same Git object format" unless format == git(destination, "rev-parse", "--show-object-format").strip

roots = git(source, "ls-tree", "-dz", "--name-only", ref).split("\0")
abort "Unknown source project: #{(projects - roots).join(', ')}" unless (projects - roots).empty?
roots &= projects unless projects.empty?
abort "No source projects" if roots.empty?
legacy = tree(source, ref, *roots.map { |project| "#{project}/review" }, sizes: true)
boards = tree(destination, "HEAD", "README.md")
abort "Destination needs a committed root README.md" unless boards.key?("README.md")
puts(apply ? "Applying migration" : "Dry run (pass --apply to copy)")
puts "Legacy Git tree #{ref}"

planned = {}
problems = []
legacy.group_by { |path, _| path.split("/").first }.sort.each do |project, entries|
  board = mappings.fetch(project, project)
  board_path = File.join(destination, board)
  puts "#{project} → #{board}/review: #{entries.size} files, #{entries.sum { |_, entry| entry.last || 0 }} bytes"
  if File.symlink?(board_path) || File.symlink?(File.join(board_path, "review")) ||
     !tree(destination, "HEAD", "#{board}/README.md").key?("#{board}/README.md")
    problems << "#{project}: no committed board at #{board} or a destination path is a symlink"
    next
  end

  tracked = tree(destination, "HEAD", "#{board}/review")
  entries.group_by { |path, _| path.split("/")[2] }.sort_by { |request, _| request.to_s }.each do |request, group|
    label = "#{board}/review/#{request}"
    target = File.join(destination, label)
    files = group.to_h.transform_keys { |path| path.split("/", 4)[3].to_s }
    if files.any? { |path, (mode, kind, _, _)| path.empty? || kind != "blob" || !%w[100644 100755].include?(mode) }
      problems << "#{label}: review tree contains a non-regular file"
      next
    end
    if files.any? { |_, entry| entry.last > 100 * 1024 * 1024 }
      problems << "#{label}: a file exceeds GitHub's 100 MiB plain Git limit"
      next
    end
    manifest = files["review.md"]
    unless manifest
      problems << "#{label}: missing review.md"
      next
    end
    if File.symlink?(target)
      problems << "#{label}: destination is a symlink"
      next
    end
    existing = tracked.select { |path, _| path == label || path.start_with?("#{label}/") }
    if File.exist?(target) || !existing.empty?
      identical = files.all? do |relative, (mode, _, oid, _)|
        path = "#{label}/#{relative}"
        local = File.join(destination, path)
        if File.exist?(local) || File.symlink?(local)
          File.file?(local) && !File.symlink?(local) && File.realpath(local).start_with?("#{target}/") &&
            digest_file(local, format) == oid
        else
          existing[path]&.values_at(0, 2) == [mode, oid]
        end
      end
      puts "  #{request}: #{identical ? 'source files already present' : 'kept existing request; reconcile differences before retiring the source'}"
      next
    end
    errors = validate_manifest(git(source, "cat-file", "blob", manifest[2]).force_encoding("UTF-8"), files)
    problems.concat(errors.map { |error| "#{label}: #{error}" })
    if planned.key?(target)
      problems << "#{label}: more than one source maps to this request"
    elsif errors.empty?
      puts "  #{request}: ready to copy"
      planned[target] = files
    end
  end
end

unless problems.empty?
  warn problems.join("\n")
  abort "Migration has unresolved paths or files. No requests copied."
end
planned.each { |target, files| copy_request(source, target, files, format) } if apply
puts "#{planned.size} requests #{apply ? 'copied and verified' : 'ready'}."
