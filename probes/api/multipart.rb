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
