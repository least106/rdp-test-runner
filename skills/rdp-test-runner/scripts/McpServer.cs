// Local stdio only. No listeners, persistent state or queue ownership.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace RdpTest;

public sealed class McpServer
{
    const int MaxLine = 64 * 1024;
    static readonly JsonDocumentOptions Strict = new() { MaxDepth = 24, AllowDuplicateProperties = false };
    static readonly UTF8Encoding Utf8 = new(false, true);
    readonly McpTools tools;
    readonly object gate = new();
    readonly Dictionary<string, Call> pending = new();
    readonly StreamWriter output = new(Console.OpenStandardOutput(), Utf8) { AutoFlush = true, NewLine = "\n" };
    string version;
    bool ready;

    sealed class Call
    {
        public readonly CancellationTokenSource Stop = new();
        public Task Work;
        public bool Waiting;
    }

    public McpServer(string shell, string entry, string root) => tools = new(shell, entry, root);

    // Do not let an oversized message consume unbounded memory or split into two calls.
    public void Run()
    {
        var input = Console.OpenStandardInput();
        var buffer = new byte[4096];
        var line = new byte[MaxLine];
        int length = 0, count;
        try
        {
            while ((count = input.Read(buffer)) > 0)
                for (int i = 0; i < count; ++i)
                {
                    if (buffer[i] != '\n')
                    {
                        if (length < MaxLine) line[length++] = buffer[i];
                        else length = MaxLine + 1;
                        continue;
                    }
                    if (length > MaxLine) Error(null, -32600, "Message exceeds 64 KiB.");
                    else Handle(line.AsSpan(0, length));
                    length = 0;
                }
        }
        finally
        {
            Task[] running;
            lock (gate)
            {
                // A transport disconnect never invokes the runner's cancel command.
                foreach (var call in pending.Values) call.Stop.Cancel();
                running = pending.Values.Select(c => c.Work).ToArray();
            }
            try { Task.WaitAll(running); }
            finally { tools.Dispose(); }
        }
    }

    void Write(object message)
    {
        lock (gate) output.WriteLine(JsonSerializer.Serialize(message));
    }

    void Error(JsonNode id, int code, string message) =>
        Write(new { jsonrpc = "2.0", id, error = new { code, message } });

    static bool ValidId(JsonNode id) => id is JsonValue v &&
        (v.TryGetValue<string>(out _) || v.TryGetValue<long>(out _));

    internal static string Text(JsonNode n) => n is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;

    // System.Text.Json defers decoding of escaped keys and strings. Reject malformed
    // surrogate pairs here, not later while dispatching or serializing a response.
    static void ValidateStrings(JsonNode node)
    {
        if (node is JsonObject obj)
            foreach (var pair in obj) ValidateStrings(pair.Value);
        else if (node is JsonArray array)
            foreach (var item in array) ValidateStrings(item);
        else if (node?.GetValueKind() == JsonValueKind.String) _ = node.GetValue<string>();
    }

    void Handle(ReadOnlySpan<byte> bytes)
    {
        JsonObject request;
        try
        {
            request = JsonNode.Parse(Utf8.GetString(bytes), documentOptions: Strict) as JsonObject;
            ValidateStrings(request);
        }
        catch (Exception ex) when (ex is JsonException or ArgumentException or InvalidOperationException)
        {
            Error(null, -32700, "Invalid JSON.");
            return;
        }

        if (request == null || Text(request["jsonrpc"]) != "2.0" || Text(request["method"]) is not string method ||
            request.ContainsKey("result") || request.ContainsKey("error") ||
            (request.ContainsKey("id") && !ValidId(request["id"])))
        {
            Error(null, -32600, "Invalid JSON-RPC request.");
            return;
        }
        var id = request["id"];
        var args = request["params"] as JsonObject;
        if (request.ContainsKey("params") && args == null)
        {
            if (id != null) Error(id, -32602, "Expected object parameters.");
            return;
        }
        args ??= new();
        if (id == null)
        {
            if (method == "notifications/initialized" && version != null) ready = true;
            if (method == "notifications/cancelled" && ValidId(args["requestId"]))
                lock (gate)
                    if (pending.TryGetValue(args["requestId"].ToJsonString(), out var active)) active.Stop.Cancel();
            return;
        }

        void Reply(object result) => Write(new { jsonrpc = "2.0", id, result });
        string key = id.ToJsonString();
        lock (gate)
            if (pending.ContainsKey(key)) { Error(id, -32600, "Duplicate in-flight request ID."); return; }
        if (method == "ping") { Reply(new { }); return; }
        if (method == "initialize" && version == null)
        {
            if (Text(args["protocolVersion"]) is not string requested || args["capabilities"] is not JsonObject ||
                args["clientInfo"] is not JsonObject info || Text(info["name"]) == null || Text(info["version"]) == null)
            {
                Error(id, -32602, "Expected protocolVersion, capabilities and clientInfo.");
                return;
            }
            version = requested is "2025-06-18" or "2025-03-26" or "2024-11-05" ? requested : "2025-11-25";
            Reply(new { protocolVersion = version, capabilities = new { tools = new { listChanged = false } },
                        serverInfo = new { name = "rdp-test-runner", version = "0.4.5" } });
            return;
        }
        if (!ready || method == "initialize") { Error(id, -32600, "Check initialization sequence."); return; }
        if (method == "tools/list")
        {
            if (args.ContainsKey("cursor")) { Error(id, -32602, "No further pages."); return; }
            Reply(new { tools = McpTools.List() });
            return;
        }
        if (method != "tools/call") { Error(id, -32601, "Method not found."); return; }
        string name = Text(args["name"]);
        if (name == null || !McpTools.Known(name) || (args.ContainsKey("arguments") && args["arguments"] is not JsonObject)
            || args.Any(p => p.Key is not ("name" or "arguments" or "_meta")))
        {
            Error(id, -32602, "Unknown tool or invalid call parameters.");
            return;
        }
        lock (gate)
        {
            // Keep capacity for a status query or explicit cancellation during cold starts.
            bool wait = name == "rdp_wait";
            int limit = name is "rdp_status" or "rdp_cancel" ? 4 : 3;
            if (pending.Count >= limit || (wait && pending.Values.Count(x => x.Waiting) >= 2))
            {
                Error(id, -32000, "Busy. Retry later with the same job ID.");
                return;
            }
            var call = new Call { Waiting = wait };
            pending.Add(key, call);
            long received = Stopwatch.GetTimestamp();
            call.Work = Task.Run(async () =>
            {
                try
                {
                    var (data, failed, png) = await tools.Invoke(name, args["arguments"] as JsonObject ?? new(), received, call.Stop.Token);
                    var content = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = data.ToJsonString() });
                    if (png != null) content.Add(new JsonObject { ["type"] = "image", ["mimeType"] = "image/png", ["data"] = png });
                    var result = new JsonObject {
                        ["content"] = content,
                        ["isError"] = failed
                    };
                    if (version is "2025-11-25" or "2025-06-18") result["structuredContent"] = data;
                    lock (gate) if (!call.Stop.IsCancellationRequested) Reply(result);
                }
                catch (OperationCanceledException) when (call.Stop.IsCancellationRequested) { }
                catch (IOException) { /* The host closed stdout. */ }
                catch (Exception) { if (!call.Stop.IsCancellationRequested) Error(id, -32603, "Internal tool error."); }
                finally
                {
                    lock (gate) pending.Remove(key);
                    call.Stop.Dispose();
                }
            });
        }
    }
}
