using System;
using System.ComponentModel;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

namespace PortBridge;

internal sealed class JobProcess : IDisposable
{
    private readonly SafeFileHandle job, process;
    private readonly TaskCompletionSource<bool> drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int closing;
    internal Task Drained => drained.Task;
    internal int Id { get; }
    internal bool HasExited => WaitForSingleObject(process, 0) == 0;
    internal Task<string> Output { get; }
    internal Task<string> Errors { get; }

    private JobProcess(SafeFileHandle job, IntPtr process, int pid, AnonymousPipeServerStream output, AnonymousPipeServerStream error)
    {
        this.job = job;
        this.process = new SafeFileHandle(process, true);
        Id = pid;
        Output = Read(output, 1024 * 1024, true);
        Errors = Read(error, 8192, false);
    }

    private static Task<string> Read(AnonymousPipeServerStream pipe, int limit, bool rejectOverflow)
    {
        return Task.Run(() =>
        {
            using (pipe)
            using (var reader = new StreamReader(pipe, Encoding.UTF8))
            {
                var text = new StringBuilder();
                var buffer = new char[2048];
                int count;
                bool overflow = false;
                while ((count = reader.Read(buffer, 0, buffer.Length)) > 0)
                {
                    text.Append(buffer, 0, count);
                    if (text.Length <= limit) continue;
                    text.Remove(0, text.Length - limit);
                    overflow = true;
                }
                if (overflow && rejectOverflow) throw new IOException("SSH 配置输出过大。");
                return text.ToString().TrimEnd();
            }
        });
    }

    internal static string Quote(string value)
    {
        if (value.Length > 0 && value.All(c => !char.IsWhiteSpace(c) && c != '"')) return value;
        var result = new StringBuilder("\"");
        int slashes = 0;
        foreach (char c in value)
        {
            if (c == '\\') { slashes++; continue; }
            if (c == '"') { result.Append('\\', slashes * 2 + 1); result.Append('"'); }
            else { result.Append('\\', slashes); result.Append(c); }
            slashes = 0;
        }
        return result.Append('\\', slashes * 2).Append('"').ToString();
    }

    internal static JobProcess Start(string executable, params string[] args)
    {
        var job = CreateJobObject(IntPtr.Zero, null);
        if (job.IsInvalid) throw new Win32Exception();
        AnonymousPipeServerStream output = null, error = null;
        try
        {
            var limits = new ExtendedJobLimits { Basic = new BasicJobLimits { Flags = 0x2000 } };
            if (!SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(typeof(ExtendedJobLimits))))
                throw new Win32Exception();

            output = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable);
            error = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable);
            var security = new SecurityAttributes { Length = Marshal.SizeOf(typeof(SecurityAttributes)), Inherit = true };
            using (var input = CreateFile("NUL", 0x80000000u, 3, ref security, 3, 0, IntPtr.Zero))
            using (var attributes = new StartupAttributes())
            {
                if (input.IsInvalid) throw new Win32Exception();
                var handles = new[] { input.DangerousGetHandle(), output.ClientSafePipeHandle.DangerousGetHandle(),
                                      error.ClientSafePipeHandle.DangerousGetHandle() };
                // Associate SSH with its job during process creation, before it can launch a jump host.
                attributes.Set(0x0002000D, new[] { job.DangerousGetHandle() });
                attributes.Set(0x00020002, handles);
                var startup = new StartupInfoEx {
                    Info = new StartupInfo { Size = Marshal.SizeOf(typeof(StartupInfoEx)), Flags = 0x100,
                        Input = handles[0], Output = handles[1], Error = handles[2] }, Attributes = attributes.List
                };
                var command = new StringBuilder(Quote(executable) + " " + string.Join(" ", args.Select(Quote)));
                if (!CreateProcess(executable, command, IntPtr.Zero, IntPtr.Zero, true, 0x08080000,
                                   IntPtr.Zero, null, ref startup, out ProcessInfo pi))
                    throw new Win32Exception();
                CloseHandle(pi.Thread);
                output.DisposeLocalCopyOfClientHandle();
                error.DisposeLocalCopyOfClientHandle();
                return new JobProcess(job, pi.Process, pi.ProcessId, output, error);
            }
        }
        catch
        {
            job.Dispose();
            output?.Dispose();
            error?.Dispose();
            throw;
        }
    }

    internal int ExitCode()
    {
        if (!GetExitCodeProcess(process, out uint code)) throw new Win32Exception();
        return (int)code;
    }

    public void Dispose()
    {
        if (System.Threading.Interlocked.Exchange(ref closing, 1) != 0) return;
        job.Dispose();
        _ = DrainAsync();
    }

    private async Task DrainAsync()
    {
        try
        {
            await Task.Run(() => WaitForSingleObject(process, uint.MaxValue)).ConfigureAwait(false);
            await Task.WhenAll(Output, Errors).ConfigureAwait(false);
        }
        catch (Exception e) when (e is IOException || e is ObjectDisposedException) { }
        finally
        {
            process.Dispose();
            drained.TrySetResult(true);
        }
    }

    private sealed class StartupAttributes : IDisposable
    {
        internal readonly IntPtr List;
        private readonly System.Collections.Generic.List<IntPtr> values = new();
        internal StartupAttributes()
        {
            IntPtr size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 2, 0, ref size);
            List = Marshal.AllocHGlobal(size);
            if (InitializeProcThreadAttributeList(List, 2, 0, ref size)) return;
            int error = Marshal.GetLastWin32Error();
            Marshal.FreeHGlobal(List);
            throw new Win32Exception(error);
        }

        internal void Set(int attribute, IntPtr[] handles)
        {
            int bytes = handles.Length * IntPtr.Size;
            var value = Marshal.AllocHGlobal(bytes);
            values.Add(value);
            Marshal.Copy(handles, 0, value, handles.Length);
            if (!UpdateProcThreadAttribute(List, 0, (IntPtr)attribute, value, (IntPtr)bytes, IntPtr.Zero, IntPtr.Zero))
                throw new Win32Exception();
        }

        public void Dispose()
        {
            DeleteProcThreadAttributeList(List);
            foreach (IntPtr value in values) Marshal.FreeHGlobal(value);
            Marshal.FreeHGlobal(List);
        }
    }

    [StructLayout(LayoutKind.Sequential)] private struct SecurityAttributes { internal int Length; internal IntPtr Descriptor; internal bool Inherit; }
    [StructLayout(LayoutKind.Sequential)] private struct BasicJobLimits {
        internal long ProcessTime, JobTime; internal uint Flags; internal UIntPtr MinWorkingSet, MaxWorkingSet;
        internal uint ActiveProcessLimit; internal UIntPtr Affinity; internal uint Priority, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)] private struct ExtendedJobLimits {
        internal BasicJobLimits Basic; internal ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
        internal UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }
    [StructLayout(LayoutKind.Sequential)] private struct StartupInfo {
        internal int Size; internal IntPtr Reserved, Desktop, Title; internal uint X, Y, XSize, YSize, XCount, YCount, Fill, Flags;
        internal ushort ShowWindow, ReservedSize; internal IntPtr ReservedData, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)] private struct StartupInfoEx { internal StartupInfo Info; internal IntPtr Attributes; }
    [StructLayout(LayoutKind.Sequential)] private struct ProcessInfo { internal IntPtr Process, Thread; internal int ProcessId, ThreadId; }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern SafeFileHandle CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref ExtendedJobLimits limits, int length);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool UpdateProcThreadAttribute(IntPtr list, int flags, IntPtr attr, IntPtr value, IntPtr size, IntPtr oldValue, IntPtr returnSize);
    [DllImport("kernel32.dll")] private static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern SafeFileHandle CreateFile(string path, uint access, uint share, ref SecurityAttributes attributes, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool CreateProcess(string app, StringBuilder command, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string directory, ref StartupInfoEx startup, out ProcessInfo process);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetExitCodeProcess(SafeFileHandle process, out uint code);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(SafeFileHandle handle, uint timeout);
}
