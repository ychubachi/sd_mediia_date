# 写真・動画ファイルから撮影日時を読む（file_date_scan.rb と pictures_copy.rb で共用）。
#
#     MediaDate.date_taken(path)  # => Time または nil

# JPEG と TIFF 形式（多くの RAW: DNG, CR2, NEF, ARW など）から EXIF の撮影日時を読む。
# ISO BMFF 形式（HEIC, MP4, MOV）は Bmff モジュールに任せる。
module Exif
  TAG_DATETIME          = 0x0132 # 更新日時（IFD0）
  TAG_EXIF_IFD          = 0x8769 # Exif IFD へのポインタ
  TAG_DATETIME_ORIGINAL = 0x9003 # 撮影日時
  TAG_DATETIME_DIGITIZED = 0x9004 # デジタル化日時

  module_function

  # 撮影日時を Time で返す。読めなければ nil。
  def date_taken(path)
    File.open(path, "rb") do |io|
      head = io.read(8)
      return nil unless head && head.bytesize == 8

      if head.start_with?("\xFF\xD8".b)
        base = find_jpeg_tiff(io)
        base && read_tiff_date(io, base)
      elsif head.start_with?("II*\0".b, "MM\0*".b)
        read_tiff_date(io, 0)
      elsif Bmff::TOP_LEVEL_TYPES.include?(head[4, 4])
        Bmff.date_taken(io)
      end
    end
  rescue StandardError # 壊れたファイルなどは「撮影日なし」とする
    nil
  end

  # JPEG の APP1(Exif) セグメントを探し、TIFF ヘッダの位置を返す。
  def find_jpeg_tiff(io)
    io.seek(2)
    loop do
      marker = io.read(2)
      return nil unless marker && marker.bytesize == 2 && marker.getbyte(0) == 0xFF
      type = marker.getbyte(1)
      return nil if type == 0xDA || type == 0xD9 # 画像データ開始 / 終了
      len = io.read(2)&.unpack1("n")
      return nil unless len && len >= 2
      if type == 0xE1 && io.read(6) == "Exif\0\0".b
        return io.pos
      end
      io.seek(io.pos - (type == 0xE1 ? 6 : 0) + len - 2)
    end
  end

  def read_tiff_date(io, base)
    io.seek(base)
    order = io.read(2)
    fmt16, fmt32 =
      case order
      when "II" then ["v", "V"]
      when "MM" then ["n", "N"]
      else return nil
      end
    io.read(2) # 42
    ifd0 = io.read(4)&.unpack1(fmt32)
    return nil unless ifd0

    entries0 = read_ifd(io, base, ifd0, fmt16, fmt32)
    exif_ptr = entries0[TAG_EXIF_IFD]
    entries_exif = exif_ptr ? read_ifd(io, base, exif_ptr[:value], fmt16, fmt32) : {}

    [entries_exif[TAG_DATETIME_ORIGINAL], entries_exif[TAG_DATETIME_DIGITIZED], entries0[TAG_DATETIME]]
      .compact
      .each do |e|
        t = parse_date(read_ascii(io, base, e))
        return t if t
      end
    nil
  end

  # IFD を読んで { tag => {type:, count:, value:, raw:} } を返す。
  def read_ifd(io, base, offset, fmt16, fmt32)
    io.seek(base + offset)
    n = io.read(2)&.unpack1(fmt16)
    return {} unless n && n < 1000
    entries = {}
    n.times do
      ent = io.read(12)
      break unless ent && ent.bytesize == 12
      tag, type, count = ent[0, 8].unpack("#{fmt16}#{fmt16}#{fmt32}")
      entries[tag] = { type: type, count: count, raw: ent[8, 4], value: ent[8, 4].unpack1(fmt32) }
    end
    entries
  end

  def read_ascii(io, base, entry)
    return nil unless entry[:type] == 2 # ASCII
    if entry[:count] <= 4
      entry[:raw][0, entry[:count]]
    else
      io.seek(base + entry[:value])
      io.read([entry[:count], 64].min)
    end
  end

  # "YYYY:MM:DD HH:MM:SS" を Time に変換する。
  def parse_date(str)
    return nil unless str
    m = str.match(/(\d{4}):(\d{2}):(\d{2}) (\d{2}):(\d{2}):(\d{2})/)
    return nil unless m
    y, mo, d, h, mi, s = m.captures.map(&:to_i)
    return nil if y < 1900 || mo < 1 || d < 1 # 0000:00:00 などの無効値
    Time.new(y, mo, d, h, mi, s)
  rescue ArgumentError
    nil
  end
end

# ISO BMFF 形式（HEIC/HEIF, MP4, MOV, 3GP など）から撮影日時を読む。
# HEIC は埋め込まれた EXIF を、動画は moov/mvhd の作成日時を使う。
module Bmff
  TOP_LEVEL_TYPES = %w[ftyp moov mdat wide free skip].freeze
  MAC_EPOCH = Time.utc(1904, 1, 1) # mvhd の日時の基準

  module_function

  def date_taken(io)
    size = io.size
    boxes = children(io, 0, size)
    if (meta = boxes["meta"])
      t = heif_exif_date(io, meta)
      return t if t
    end
    if (moov = boxes["moov"])
      mvhd = children(io, moov[:body], moov[:end])["mvhd"]
      return mvhd_date(io, mvhd) if mvhd
    end
    nil
  end

  # start..stop の範囲にある子ボックスを { type => {body:, end:} } で返す（同じ型は最初のもの）。
  def children(io, start, stop)
    boxes = {}
    pos = start
    while pos + 8 <= stop
      io.seek(pos)
      len, type = io.read(8).unpack("Na4")
      header = 8
      if len == 1
        len = io.read(8).unpack1("Q>")
        header = 16
      elsif len == 0
        len = stop - pos
      end
      break if len < header || pos + len > stop
      boxes[type] ||= { body: pos + header, end: pos + len }
      pos += len
    end
    boxes
  end

  def read_uint(io, bytes)
    return 0 if bytes == 0
    io.read(bytes).unpack1({ 2 => "n", 4 => "N", 8 => "Q>" }.fetch(bytes))
  end

  # HEIF の meta ボックスから Exif アイテムを探し、その中の撮影日時を読む。
  def heif_exif_date(io, meta)
    boxes = children(io, meta[:body] + 4, meta[:end]) # meta は FullBox
    iinf = boxes["iinf"]
    iloc = boxes["iloc"]
    return nil unless iinf && iloc

    exif_id = find_exif_item(io, iinf)
    return nil unless exif_id
    offset = find_item_offset(io, iloc, exif_id)
    return nil unless offset

    # Exif アイテムの先頭 4 バイトは TIFF ヘッダまでのオフセット
    io.seek(offset)
    skip = read_uint(io, 4)
    Exif.read_tiff_date(io, offset + 4 + skip)
  end

  def find_exif_item(io, iinf)
    io.seek(iinf[:body])
    version = io.read(4).getbyte(0)
    io.read(version == 0 ? 2 : 4)
    children_all(io, io.pos, iinf[:end]).each do |type, body, _stop|
      next unless type == "infe"
      io.seek(body)
      v = io.read(4).getbyte(0)
      next if v < 2
      item_id = read_uint(io, v == 2 ? 2 : 4)
      io.read(2) # item_protection_index
      return item_id if io.read(4) == "Exif"
    end
    nil
  end

  # 同じ型が複数並ぶボックス（infe）用に、すべての子を [type, body, end] で返す。
  def children_all(io, start, stop)
    list = []
    pos = start
    while pos + 8 <= stop
      io.seek(pos)
      len, type = io.read(8).unpack("Na4")
      break if len < 8 || pos + len > stop
      list << [type, pos + 8, pos + len]
      pos += len
    end
    list
  end

  def find_item_offset(io, iloc, item_id)
    io.seek(iloc[:body])
    version = io.read(4).getbyte(0)
    sizes = io.read(2).unpack("C2")
    offset_size = sizes[0] >> 4
    length_size = sizes[0] & 0x0F
    base_offset_size = sizes[1] >> 4
    index_size = version >= 1 ? sizes[1] & 0x0F : 0
    count = read_uint(io, version < 2 ? 2 : 4)

    count.times do
      id = read_uint(io, version < 2 ? 2 : 4)
      method = version >= 1 ? read_uint(io, 2) & 0x0F : 0
      io.read(2) # data_reference_index
      base = read_uint(io, base_offset_size)
      extents = read_uint(io, 2)
      first = nil
      extents.times do
        read_uint(io, index_size)
        off = read_uint(io, offset_size)
        read_uint(io, length_size)
        first ||= base + off
      end
      return (method == 0 ? first : nil) if id == item_id # idat 格納などは未対応
    end
    nil
  end

  # 動画の作成日時（UTC で記録）をローカル時刻にして返す。
  def mvhd_date(io, mvhd)
    io.seek(mvhd[:body])
    version = io.read(4).getbyte(0)
    secs = read_uint(io, version == 1 ? 8 : 4)
    return nil if secs == 0
    t = (MAC_EPOCH + secs).localtime
    t.year < 1971 ? nil : t
  end
end

module MediaDate
  module_function

  # 撮影日時を Time で返す。読めなければ nil。
  def date_taken(path)
    Exif.date_taken(path)
  end
end
