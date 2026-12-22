#!/usr/bin/env ruby
# 指定したフォルダ（SDカードなど）以下の全ファイルを調べ、
# 日時の新しい順・古い順に上位のファイルを表示する。
#
# 使い方:
#     ruby file_date_scan.rb /mnt/e          # ファイルの更新日時で調べる
#     ruby file_date_scan.rb --exif /mnt/e   # 写真・動画の撮影日で調べる
#     ruby file_date_scan.rb --top 5 /mnt/e  # 表示する件数を変える（既定: 3）
require "find"
require "optparse"
require_relative "media_date"

def scan(root, use_exif)
  found = [] # [time, path]
  no_exif = 0
  errors = 0

  Find.find(root) do |path|
    begin
      st = File.lstat(path)
    rescue SystemCallError => e
      errors += 1
      warn "警告: 読み込めません: #{path} (#{e.message})"
      Find.prune
      next
    end

    if st.directory?
      unless File.readable?(path) && File.executable?(path)
        errors += 1
        warn "警告: 読み込めません: #{path}"
        Find.prune
      end
      next
    end
    next unless st.file?

    if use_exif
      time = MediaDate.date_taken(path)
      unless time
        no_exif += 1
        next
      end
    else
      time = st.mtime
    end

    found << [time, path]
  end

  [found.sort_by! { |time, path| [time, path] }, no_exif, errors]
end

def fmt(time)
  time.strftime("%Y-%m-%d %H:%M:%S")
end

use_exif = false
top = 3
parser = OptionParser.new do |opts|
  opts.banner = "使い方: ruby #{File.basename($0)} [--exif] [--top N] 調べるフォルダ（例: /mnt/e）"
  opts.on("-e", "--exif", "写真・動画の撮影日で調べる（JPEG, TIFF/RAW, HEIC, MP4/MOV）") { use_exif = true }
  opts.on("-n", "--top N", Integer, "新しい順・古い順に表示する件数（既定: 3）") { |n| top = n }
end
parser.parse!

if ARGV.size != 1
  warn parser.banner
  exit 1
end

root = ARGV[0]
abort "エラー: フォルダが見つかりません: #{root}" unless File.directory?(root)

abort "エラー: --top には 1 以上を指定してください" if top < 1

found, no_exif, errors = scan(root, use_exif)

if found.empty?
  puts use_exif ? "撮影日のあるファイルが見つかりませんでした。" : "ファイルが見つかりませんでした。"
  exit
end

label = use_exif ? "撮影日" : "日付"
puts "対象ファイル数: #{found.size}"
[["新しい順", found.last(top).reverse], ["古い順", found.first(top)]].each do |title, list|
  puts
  puts "#{title}（#{label}・上位#{list.size}件）"
  list.each.with_index(1) { |(time, path), i| puts "  #{i}. #{fmt(time)}  #{path}" }
end
puts
puts "（撮影日のないファイル: #{no_exif} 件）" if use_exif && no_exif > 0
puts "（読み込めなかった項目: #{errors} 件）" if errors > 0
