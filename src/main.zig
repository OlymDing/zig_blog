const std = @import("std");
const net = std.net;
const http = std.http;
const fs = std.fs;
const mem = std.mem;
const Allocator = mem.Allocator;

// 简单的内存博客存储
const BlogPost = struct {
    id: usize,
    title: []const u8,
    content: []const u8,
    created_at: []const u8,
};

var gpa = std.heap.GeneralPurposeAllocator(.{}){};
const allocator = gpa.allocator();

var posts = std.ArrayList(BlogPost).init(allocator);
var next_id: usize = 1;

pub fn main() !void {
    std.debug.print("Starting Simple Blog Server on http://localhost:8080\n", .{});

    // 创建服务器
    var server = net.Server.init(.{
        .reuse_address = true,
    });
    
    try server.listen(try net.Address.parseIp("127.0.0.1", 8080));
    
    // 主循环
    while (true) {
        if (server.accept()) |conn| {
            defer conn.stream.close();
            handleConnection(conn.stream) catch |err| {
                std.debug.print("Error handling connection: {}\n", .{err});
            };
        } else |err| {
            std.debug.print("Error accepting connection: {}\n", .{err});
        }
    }
}

fn handleConnection(stream: net.Stream) !void {
    var buffer: [8192]u8 = undefined;
    const bytes_read = try stream.reader().read(&buffer);
    
    if (bytes_read == 0) return;
    
    const request = buffer[0..bytes_read];
    const headers_end = mem.indexOf(u8, request, "\r\n\r\n");
    
    if (headers_end == null) {
        try sendResponse(stream, 400, "text/plain", "Bad Request");
        return;
    }
    
    const request_line = mem.sliceTo(request[0..headers_end.?], '\n');
    const parts = mem.split(u8, request_line, " ");
    
    var iter = parts;
    const method = iter.next() orelse {
        try sendResponse(stream, 400, "text/plain", "Bad Request");
        return;
    };
    const path = iter.next() orelse {
        try sendResponse(stream, 400, "text/plain", "Bad Request");
        return;
    };
    
    // 处理不同路由
    if (mem.eql(u8, method, "GET")) {
        if (mem.eql(u8, path, "/") or mem.eql(u8, path, "/index.html")) {
            try serveHtml(stream, "src/public/index.html");
        } else if (mem.eql(u8, path, "/api/posts")) {
            try servePosts(stream);
        } else {
            try sendResponse(stream, 404, "text/plain", "Not Found");
        }
    } else if (mem.eql(u8, method, "POST")) {
        if (mem.eql(u8, path, "/api/posts")) {
            try handlePostRequest(stream, request);
        } else {
            try sendResponse(stream, 404, "text/plain", "Not Found");
        }
    } else {
        try sendResponse(stream, 405, "text/plain", "Method Not Allowed");
    }
}

fn serveHtml(stream: net.Stream, filepath: []const u8) !void {
    const file = fs.cwd().openFile(filepath, .{}) catch |err| {
        std.debug.print("Error opening file {}: {}\n", .{filepath, err});
        try sendResponse(stream, 500, "text/plain", "Internal Server Error");
        return;
    };
    defer file.close();
    
    const stat = try file.stat();
    const content = try allocator.alloc(u8, @as(usize, stat.size));
    defer allocator.free(content);
    
    _ = try file.readAll(content);
    
    try sendResponse(stream, 200, "text/html", content);
}

fn servePosts(stream: net.Stream) !void {
    var json_builder = std.ArrayList(u8).init(allocator);
    defer json_builder.deinit();
    
    const writer = json_builder.writer();
    
    try writer.writeAll("{\"posts\":[");
    
    for (posts.items, 0..) |post, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.print(
            \\{{"id":{},"title":"{s}","content":"{s}","created_at":"{s}"}}
        , .{ post.id, escapeJson(post.title), escapeJson(post.content), post.created_at });
    }
    
    try writer.writeAll("]}");
    
    try sendResponse(stream, 200, "application/json", json_builder.items);
}

fn handlePostRequest(stream: net.Stream, request: []const u8) !void {
    const headers_end = mem.indexOf(u8, request, "\r\n\r\n").?;
    const body_start = headers_end + 4;
    
    if (body_start >= request.len) {
        try sendResponse(stream, 400, "text/plain", "No body");
        return;
    }
    
    const body = request[body_start..];
    
    // 简单的表单解析
    var title_slice: ?[]const u8 = null;
    var content_slice: ?[]const u8 = null;
    
    var pairs = mem.split(u8, body, "&");
    while (pairs.next()) |pair| {
        var kv = mem.split(u8, pair, "=");
        const key = kv.next() orelse continue;
        const value = kv.next() orelse "";
        
        if (mem.eql(u8, key, "title")) {
            title_slice = try std.Uri.percentDecode(allocator, value);
        } else if (mem.eql(u8, key, "content")) {
            content_slice = try std.Uri.percentDecode(allocator, value);
        }
    }
    
    const title = title_slice orelse "Untitled";
    const content = content_slice orelse "";
    
    if (title.len == 0) {
        try sendResponse(stream, 400, "text/plain", "Title is required");
        return;
    }
    
    const timestamp = try getCurrentTimestamp();
    
    const new_post = BlogPost{
        .id = next_id,
        .title = try allocator.dupe(u8, title),
        .content = try allocator.dupe(u8, content),
        .created_at = timestamp,
    };
    
    try posts.append(new_post);
    next_id += 1;
    
    try sendResponse(stream, 201, "application/json", 
        \\{"status":"success","message":"Blog post created"}
    );
}

fn sendResponse(stream: net.Stream, status: u16, content_type: []const u8, body: []const u8) !void {
    const writer = stream.writer();
    
    try writer.print("HTTP/1.1 {d} {s}\r\n", .{status, statusText(status)});
    try writer.print("Content-Type: {s}; charset=utf-8\r\n", .{content_type});
    try writer.print("Content-Length: {d}\r\n", .{body.len});
    try writer.writeAll("Connection: close\r\n");
    try writer.writeAll("Access-Control-Allow-Origin: *\r\n");
    try writer.writeAll("\r\n");
    
    if (body.len > 0) {
        try writer.writeAll(body);
    }
}

fn statusText(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        201 => "Created",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        500 => "Internal Server Error",
        else => "Unknown",
    };
}

fn escapeJson(str: []const u8) []const u8 {
    // 简单的JSON转义
    var result = std.ArrayList(u8).init(allocator);
    defer result.deinit();
    
    for (str) |char| {
        switch (char) {
            '"' => result.writer().writeAll("\\\"") catch continue,
            '\\' => result.writer().writeAll("\\\\") catch continue,
            '\n' => result.writer().writeAll("\\n") catch continue,
            '\r' => result.writer().writeAll("\\r") catch continue,
            '\t' => result.writer().writeAll("\\t") catch continue,
            else => result.writer().writeByte(char) catch continue,
        }
    }
    
    return allocator.dupe(u8, result.items) catch str;
}

fn getCurrentTimestamp() ![]const u8 {
    const now = std.time.timestamp();
    const epoch_seconds = @as(u64, @intCast(now));
    
    var buffer: [64]u8 = undefined;
    const timestamp = try std.fmt.bufPrint(&buffer, "{}", .{epoch_seconds});
    
    return try allocator.dupe(u8, timestamp);
}
