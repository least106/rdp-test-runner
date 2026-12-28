// A single job-scoped, local rendezvous. No image files, capture loop or
// persistent broker. The worker only polls completed reads on its normal tick.
namespace RdpTest
{
    using System;
    using System.Diagnostics;
    using System.IO;
    using System.IO.Pipes;
    using System.Runtime.InteropServices;
    using System.Security.Principal;
    using System.Text;
    using System.Threading;
    using System.Threading.Tasks;
    using Microsoft.Win32.SafeHandles;

    public sealed class Observation : IDisposable
    {
        // RdpCore also builds against Framework references. Only PowerShell
        // Core hosts the pipe; never silently omit the user-only ACL.
        static PipeOptions UserOnly {
            get { return PipeOptions.Asynchronous | (PipeOptions)Enum.Parse(typeof(PipeOptions), "CurrentUserOnly"); }
        }
        const int Limit = 1536 * 1024;
        readonly string name;
        readonly int origin;
        NamedPipeServerStream server;
        Task<int> read;
        Task write;

        [DllImport("kernel32.dll")]
        static extern bool GetNamedPipeClientSessionId(SafePipeHandle pipe, out int id);
        [DllImport("kernel32.dll")]
        static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out int id);
        [DllImport("kernel32.dll")]
        static extern bool GetNamedPipeServerSessionId(SafePipeHandle pipe, out int id);

        static string Name(string job, int worker)
        {
            Guid id;
            if (!Guid.TryParseExact(job, "N", out id) || id == Guid.Empty || id.ToString("N") != job || worker < 1)
                throw new ArgumentException("Invalid observation binding.");
            return "RdpTestRunner.Observe." + job + "." + worker;
        }

        public Observation(string job, int originSession)
        {
            using (var p = Process.GetCurrentProcess()) name = Name(job, p.Id);
            origin = originSession;
            Listen();
        }

        void Listen()
        {
            server = new NamedPipeServerStream(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
                UserOnly, 128, 16384);
            read = Accept(server);
            write = null;
        }

        async Task<int> Accept(NamedPipeServerStream stream)
        {
            try {
                await stream.WaitForConnectionAsync().ConfigureAwait(false);
                int session;
                if (!GetNamedPipeClientSessionId(stream.SafePipeHandle, out session) || session != origin)
                    return -1;
                var command = new byte[1];
                using (var timeout = new CancellationTokenSource(1000)) {
                    if (await stream.ReadAsync(command, 0, 1, timeout.Token).ConfigureAwait(false) == 1 &&
                        command[0] <= 1) return command[0];
                }
            } catch (IOException) {} catch (OperationCanceledException) {} catch (ObjectDisposedException) {}
            return -1;
        }

        // 0 = metadata, 1 = metadata and one PNG. A slow/closed observer
        // never holds a test open. Only one client at a time per job.
        public int Poll()
        {
            if (write != null) {
                if (!write.IsCompleted) return -1;
            } else {
                if (!read.IsCompleted) return -1;
                if (read.Status == TaskStatus.RanToCompletion && read.Result >= 0) return read.Result;
            }
            server.Dispose();
            Listen();
            return -1;
        }

        public void Reply(string json)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(json);
            if (bytes.Length < 1 || bytes.Length > Limit) throw new InvalidDataException();
            write = Send(server, bytes);
        }

        static async Task Send(NamedPipeServerStream stream, byte[] data)
        {
            try {
                using (var timeout = new CancellationTokenSource(1000)) {
                    byte[] length = BitConverter.GetBytes(data.Length);
                    await stream.WriteAsync(length, 0, 4, timeout.Token).ConfigureAwait(false);
                    await stream.WriteAsync(data, 0, data.Length, timeout.Token).ConfigureAwait(false);
                    // Do not recycle the instance while the client is draining the reply.
                    await stream.ReadAsync(length, 0, 1, timeout.Token).ConfigureAwait(false);
                }
            } catch (IOException) {} catch (OperationCanceledException) {} catch (ObjectDisposedException) {}
        }

        public void Dispose() { server.Dispose(); }

        static async Task<byte[]> ReadBytes(Stream stream, int length, CancellationToken token)
        {
            if (length <= 0 || length > Limit) throw new InvalidDataException();
            var bytes = new byte[length];
            int offset = 0;
            while (offset < length) {
                int count = await stream.ReadAsync(bytes, offset, length - offset, token).ConfigureAwait(false);
                if (count == 0) throw new EndOfStreamException();
                offset += count;
            }
            return bytes;
        }

        public static string Request(string job, int worker, int target, bool screenshot)
        {
            // The inbox Framework viewer is a client only. The worker always
            // enforces its per-user ACL. Verify server PID and session below.
#if VIEW_CLIENT
            const PipeOptions clientOptions = PipeOptions.Asynchronous;
#else
            PipeOptions clientOptions = UserOnly;
#endif
            using (var pipe = new NamedPipeClientStream(".", Name(job, worker), PipeDirection.InOut, clientOptions,
                       TokenImpersonationLevel.Anonymous)) {
                pipe.Connect(4500); // preflight may still be drawing the desktop probe
                int pid, session;
                if (!GetNamedPipeServerProcessId(pipe.SafePipeHandle, out pid) || pid != worker ||
                    !GetNamedPipeServerSessionId(pipe.SafePipeHandle, out session) || session != target)
                    throw new InvalidDataException("Observation worker changed.");
                using (var timeout = new CancellationTokenSource(2500)) {
                    var command = new byte[] { (byte)(screenshot ? 1 : 0) };
                    pipe.WriteAsync(command, 0, 1, timeout.Token).GetAwaiter().GetResult();
                    var size = ReadBytes(pipe, 4, timeout.Token).GetAwaiter().GetResult();
                    var data = ReadBytes(pipe, BitConverter.ToInt32(size, 0), timeout.Token).GetAwaiter().GetResult();
                    return new UTF8Encoding(false, true).GetString(data);
                }
            }
        }
    }
}
