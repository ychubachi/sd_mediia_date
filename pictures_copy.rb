#!/usr/bin/env ruby
# SDカードなどのフォルダから画像と動画だけを、フォルダ構造を保ったままコピーする。
# コピー先には「最も古い日付_最も新しい日付」（例: 2018-02-11_2019-12-31）のフォルダを作り、その中へコピーする。
# コピー先ファイルの日付（更新日時）は撮影日にする。撮影日が読めなければ元の更新日時にする。
#
# 使い方:
#     ruby pictures_copy.rb /mnt/e ~/Pictures/sd_backup
#     ruby pictures_copy.rb --dry-run /mnt/e ~/Pictures/sd_backup   # コピーせず内容だけ表示
require "find"
require "fileutils"
require "optparse"
require_relative "media_date"

IMAGE_EXTS = %w[
  jpg jpeg jpe heic heif hif avif png gif bmp tif tiff webp
  dng cr2 cr3 crw nef nrw arw srf sr2 orf rw2 raf pef srw rwl x3f 3fr iiq
].freeze
VIDEO_EXTS = %w[
  mp4 m4v mov 3gp 3g2 avi mts m2ts mpg mpeg wmv mkv webm insv lrv
].freeze
MEDIA_EXTS = (IMAGE_EXTS + VIDEO_EXTS).to_h { |e| [".#{e}", true] }.freeze

def media_file?(path)
  name = File.basename(path)
  return false if name.start_with?("._") # macOS が作る付属ファイル
  MEDIA_EXTS.key?(File.extname(name).downcase)
end

def fmt(time)
  time.strftime("%Y-%m-%d %H:%M:%S")
end

# コピー元の画像・動画を集め、[{src:, rel:, time:, taken:}, ...] とエラー件数を返す。
def collect(src_root)
  items = []
  errors = 0

  Find.find(src_root) do |src|
    begin
      st = File.lstat(src)
    rescue SystemCallError => e
      errors += 1
      warn "警告: 読み込めません: #{src} (#{e.message})"
      Find.prune
      next
    end

    if st.directory?
      unless File.readable?(src) && File.executable?(src)
        errors += 1
        warn "警告: 読み込めません: #{src}"
        Find.prune
      end
      next
    end
    next unless st.file? && media_file?(src)

    taken = MediaDate.date_taken(src)
    items << {
      src: src,
      rel: src.delete_prefix(src_root).delete_prefix("/"),
      time: taken || st.mtime,
      taken: !taken.nil?,
    }
  end

  [items, errors]
end

dry_run = false
parser = OptionParser.new do |opts|
  opts.banner = "使い方: ruby #{File.basename($0)} [--dry-run] コピー元フォルダ コピー先フォルダ"
  opts.on("-n", "--dry-run", "コピーせず、コピーする予定のファイルだけ表示する") { dry_run = true }
end
parser.parse!

if ARGV.size != 2
  warn parser.banner
  exit 1
end

src_root = File.expand_path(ARGV[0])
dest_parent = File.expand_path(ARGV[1])
abort "エラー: コピー元フォルダが見つかりません: #{src_root}" unless File.directory?(src_root)
if dest_parent == src_root || dest_parent.start_with?(src_root.chomp("/") + "/")
  abort "エラー: コピー先をコピー元の中にはできません: #{dest_parent}"
end

items, errors = collect(src_root)
if items.empty?
  puts "画像・動画が見つかりませんでした。"
  exit
end

oldest, newest = items.map { |it| it[:time] }.minmax
dest_root = File.join(dest_parent, "#{oldest.strftime('%Y-%m-%d')}_#{newest.strftime('%Y-%m-%d')}")
puts "コピー先: #{dest_root}"
puts

copied = 0
skipped = 0
exif_dated = 0

items.each do |it|
  rel = it[:rel]
  dest = File.join(dest_root, rel)
  time = it[:time]
  kind = it[:taken] ? "撮影日" : "更新日"

  if File.exist?(dest)
    skipped += 1
    puts "スキップ（既にあり）: #{rel}"
    next
  end

  if dry_run
    puts "コピー予定: #{rel}  [#{kind} #{fmt(time)}]"
  else
    tmp = "#{dest}.part"
    begin
      FileUtils.mkdir_p(File.dirname(dest))
      FileUtils.cp(it[:src], tmp) # 途中で止まっても中途半端なファイルが残らないよう一時名でコピー
      File.utime(time, time, tmp)
      File.rename(tmp, dest)
    rescue SystemCallError, IOError => e
      errors += 1
      warn "警告: コピーできません: #{rel} (#{e.message})"
      FileUtils.rm_f(tmp)
      next
    end
    puts "コピー: #{rel}  [#{kind} #{fmt(time)}]"
  end

  copied += 1
  exif_dated += 1 if it[:taken]
end

puts
puts dry_run ? "コピー予定: #{copied} 件（実際にはコピーしていません）" : "コピー: #{copied} 件"
puts "  うち撮影日を設定: #{exif_dated} 件 / 更新日のまま: #{copied - exif_dated} 件" if copied > 0
puts "スキップ（コピー先に既にあり）: #{skipped} 件" if skipped > 0
puts "読み込み・コピーできなかった項目: #{errors} 件" if errors > 0
puts "コピー先: #{dest_root}"
