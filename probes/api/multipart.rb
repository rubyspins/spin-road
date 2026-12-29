# multipart/form-data: text fields join form and params, files come back as
# Road::Upload with their exact bytes (NUL and high bytes included).
require_relative "../../lib/road"
require_relative "support"

class UploadApp < Road
  post "/logmatch" do
    image = upload("image")
    clip = upload("clip")
    parts = ["game=#{params["game"]}", "note=#{form["note"]}", "players[0][id]=#{params["players[0][id]"]}",
             "fields=#{form.keys.sort.join(",")}", "files=#{uploads.keys.sort.join(",")}"]
    if image
      bytes = []
      image.data.each_byte { |b| bytes << b.to_s }
      parts << "image=#{image.filename}|#{image.content_type}|#{image.size}|#{bytes.join(" ")}"
      saved = image.save_as("build/multipart-upload.bin")
      parts << "saved=#{File.binread(saved).bytesize}"
    end
    parts << "clip=#{clip ? clip.filename : "none"}"
    text parts.join("\n")
  end
end

BOUNDARY = "----RoadFormBoundary7MA4YWxk"
IMAGE = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x00, 0xff, 0x2d, 0x2d, 0x0d, 0x0a].pack("C*")

def part(name, value, filename = nil, type = nil)
  head = "--#{BOUNDARY}\r\nContent-Disposition: form-data; name=\"#{name}\""
  head << "; filename=\"#{filename}\"" if filename
  head << "\r\nContent-Type: #{type}" if type
  "#{head}\r\n\r\n".b + value.b + "\r\n".b
end

body = part("game", "Azul") + part("note", "Ура! ゲーム") + part("players[0][id]", "7") +
       part("image", IMAGE, "C:\\Users\\ada\\photo.png", "image/png") + part("clip", "", "", "application/octet-stream") +
       "--#{BOUNDARY}--\r\n".b
head = "Content-Type: multipart/form-data; boundary=#{BOUNDARY}\r\nContent-Length: #{body.bytesize}"
show(UploadApp, "multipart", "POST", "/logmatch", head, body)

quoted = "Content-Type: multipart/form-data; boundary=\"#{BOUNDARY}\"; charset=utf-8"
show(UploadApp, "quoted boundary", "POST", "/logmatch", quoted, part("game", "Go") + "--#{BOUNDARY}--\r\n".b)
show(UploadApp, "truncated body", "POST", "/logmatch", head, part("game", "Shogi") + "--#{BOUNDARY}\r\nContent-Disposition: form")
show(UploadApp, "no boundary", "POST", "/logmatch", "Content-Type: multipart/form-data", "junk")
show(UploadApp, "urlencoded still works", "POST", "/logmatch", "Content-Type: application/x-www-form-urlencoded", "game=Hive&note=a+b")

require "stringio"
_status, _headers, parts = UploadApp.call({ "REQUEST_METHOD" => "POST", "PATH_INFO" => "/logmatch", "QUERY_STRING" => "",
                                           "CONTENT_TYPE" => "multipart/form-data; boundary=#{BOUNDARY}",
                                           "rack.input" => StringIO.new(body) })
puts "rack: #{parts.join.split("\n").first(2).join(" ")}"

# save_as creates missing parent directories (nested relative, absolute, and spooled)
# and handles bare filenames without failing.
def remove_if_present(files, dirs)
  files.each do |path|
    File.delete(path)
  rescue Errno::ENOENT
    nil
  end
  dirs.each do |path|
    Dir.rmdir(path)
  rescue Errno::ENOENT
    nil
  end
end

nested_file = "build/multipart-nested/2026/04/photo.bin"
nested_dirs = %w[build/multipart-nested/2026/04 build/multipart-nested/2026 build/multipart-nested]
remove_if_present([nested_file], nested_dirs)

mem_upload = Road::Upload.new("image", "photo.png", "image/png", IMAGE)
saved_nested = mem_upload.save_as(nested_file)
raise "nested bytes mismatch" unless saved_nested == nested_file && File.binread(saved_nested) == IMAGE

abs_root = File.expand_path("build/multipart-abs")
abs_file = "#{abs_root}/deep/dir/photo.bin"
abs_dirs = ["#{abs_root}/deep/dir", "#{abs_root}/deep", abs_root]
remove_if_present([abs_file], abs_dirs)

spool_src = "build/multipart-spool-src.bin"
File.binwrite(spool_src, IMAGE)
spooled_upload = Road::Upload.new("image", "photo.png", "image/png", nil, spool_src)
saved_abs = spooled_upload.save_as(abs_file)
raise "abs spooled bytes mismatch" unless saved_abs == abs_file && File.binread(saved_abs) == IMAGE
raise "spool temp should have been moved" if File.exist?(spool_src)

# Re-saving into an existing directory and checking a bare filename's parent dir are no-ops.
mem_upload.save_as(nested_file)
Road.make_parent_dirs("photo.png")
raise "existing dir bytes mismatch" unless File.binread(nested_file) == IMAGE

remove_if_present([nested_file, abs_file], nested_dirs + abs_dirs)
puts "save_as mkdir: nested=#{IMAGE.bytesize} abs_spooled=#{IMAGE.bytesize}"
