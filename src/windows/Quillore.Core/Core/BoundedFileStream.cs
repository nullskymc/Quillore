namespace Quillore.Windows.Core;

/// <summary>
/// Read-only, seekable stream wrapper over a <see cref="FileStream"/> that exposes
/// a bounded byte range <c>[offset, offset + length)</c> with constant memory overhead.
/// </summary>
public sealed class BoundedFileStream : Stream
{
    private readonly FileStream _inner;
    private readonly long _offset;
    private readonly long _length;
    private long _position;
    private bool _disposed;

    public BoundedFileStream(string path, long offset, long length, int bufferSize = 65536)
    {
        if (offset < 0) throw new ArgumentOutOfRangeException(nameof(offset));
        if (length < 0) throw new ArgumentOutOfRangeException(nameof(length));

        var fs = new FileStream(
            path,
            FileMode.Open,
            FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete,
            bufferSize: bufferSize,
            options: FileOptions.SequentialScan);
        try
        {
            if (offset > fs.Length)
            {
                throw new ArgumentOutOfRangeException(nameof(offset), "Offset exceeds file length.");
            }
            _inner = fs;
            _offset = offset;
            _length = Math.Min(length, fs.Length - offset);
            _position = 0;
            if (_offset > 0)
            {
                _inner.Seek(_offset, SeekOrigin.Begin);
            }
        }
        catch
        {
            fs.Dispose();
            throw;
        }
    }

    public override bool CanRead => !_disposed;
    public override bool CanSeek => !_disposed;
    public override bool CanWrite => false;
    public override long Length
    {
        get
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            return _length;
        }
    }

    public override long Position
    {
        get
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            return _position;
        }
        set => Seek(value, SeekOrigin.Begin);
    }

    public override long Seek(long offset, SeekOrigin origin)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        long target = origin switch
        {
            SeekOrigin.Begin => offset,
            SeekOrigin.Current => _position + offset,
            SeekOrigin.End => _length + offset,
            _ => throw new ArgumentOutOfRangeException(nameof(origin)),
        };
        if (target < 0)
        {
            throw new IOException("Attempted to seek before the beginning of the bounded stream.");
        }
        _position = target;
        long innerTarget = Math.Min(_offset + target, _offset + _length);
        _inner.Seek(innerTarget, SeekOrigin.Begin);
        return _position;
    }

    public override int Read(byte[] buffer, int offset, int count)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ValidateBufferArguments(buffer, offset, count);
        return Read(buffer.AsSpan(offset, count));
    }

    public override int Read(Span<byte> buffer)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        long remaining = _length - _position;
        if (remaining <= 0 || buffer.Length == 0) return 0;

        int toRead = (int)Math.Min(buffer.Length, remaining);
        int read = _inner.Read(buffer[..toRead]);
        _position += read;
        return read;
    }

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        long remaining = _length - _position;
        if (remaining <= 0 || buffer.Length == 0) return 0;

        int toRead = (int)Math.Min(buffer.Length, remaining);
        int read = await _inner.ReadAsync(buffer[..toRead], cancellationToken).ConfigureAwait(false);
        _position += read;
        return read;
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ValidateBufferArguments(buffer, offset, count);
        return ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();
    }

    public override void Flush() { }
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    protected override void Dispose(bool disposing)
    {
        if (!_disposed)
        {
            _disposed = true;
            if (disposing)
            {
                _inner.Dispose();
            }
        }
        base.Dispose(disposing);
    }
}

/// <summary>
/// Precomputed HTTP response metadata and optional bounded file stream for asset serving.
/// </summary>
public sealed class AssetRangeResponse : IDisposable
{
    public int StatusCode { get; }
    public string ReasonPhrase { get; }
    public string Headers { get; }
    public Stream? Stream { get; private set; }
    public long ContentLength { get; }

    public AssetRangeResponse(int statusCode, string reasonPhrase, string headers, Stream? stream, long contentLength = 0)
    {
        StatusCode = statusCode;
        ReasonPhrase = reasonPhrase;
        Headers = headers;
        Stream = stream;
        ContentLength = contentLength;
    }

    /// <summary>
    /// Transfers ownership of the underlying stream to the caller (e.g. WebView2) so
    /// disposing this response container will not close the transferred stream.
    /// </summary>
    public Stream? DetachStream()
    {
        var s = Stream;
        Stream = null;
        return s;
    }

    public void Dispose()
    {
        Stream?.Dispose();
        Stream = null;
    }

    public const string ExposeRangeHeaders =
        "Access-Control-Expose-Headers: Accept-Ranges, Content-Length, Content-Range";

    public static AssetRangeResponse NotFound(string originHeader) =>
        new(404, "Not Found", originHeader, null, 0);

    public static AssetRangeResponse Forbidden(string originHeader) =>
        new(403, "Forbidden", originHeader, null, 0);

    public static AssetRangeResponse PrepareFileResponse(
        string fullPath,
        string method,
        string? rangeHeader,
        string contentType,
        string originHeader)
    {
        if (!File.Exists(fullPath))
        {
            return NotFound(originHeader);
        }

        var total = new FileInfo(fullPath).Length;
        long start = 0;
        long end = Math.Max(0, total - 1);
        int status = 200;
        string reason = "OK";

        if (!string.IsNullOrEmpty(rangeHeader) && rangeHeader.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase))
        {
            var rangeSpec = rangeHeader["bytes=".Length..].Trim();
            var parts = rangeSpec.Split('-', 2);
            bool valid = true;

            if (string.IsNullOrEmpty(parts[0]))
            {
                // Suffix range: bytes=-N
                if (parts.Length > 1 && long.TryParse(parts[1], out var suffix) && suffix > 0 && total > 0)
                {
                    start = Math.Max(0, total - suffix);
                    end = total - 1;
                }
                else
                {
                    valid = false;
                }
            }
            else
            {
                if (long.TryParse(parts[0], out var s))
                {
                    start = s;
                }
                else
                {
                    valid = false;
                }

                if (valid && parts.Length > 1 && !string.IsNullOrEmpty(parts[1]))
                {
                    if (long.TryParse(parts[1], out var e))
                    {
                        end = Math.Min(e, total - 1);
                    }
                    else
                    {
                        valid = false;
                    }
                }
            }

            if (!valid || start < 0 || start >= total || start > end)
            {
                return new AssetRangeResponse(
                    416,
                    "Range Not Satisfiable",
                    originHeader + $"{ExposeRangeHeaders}\r\nContent-Range: bytes */{total}",
                    null,
                    0);
            }

            status = 206;
            reason = "Partial Content";
        }

        var len = total == 0 ? 0 : (end - start + 1);
        var headers = originHeader + $"{ExposeRangeHeaders}\r\nContent-Type: {contentType}\r\nAccept-Ranges: bytes\r\nContent-Length: {len}";
        if (status == 206)
        {
            headers += $"\r\nContent-Range: bytes {start}-{end}/{total}";
        }

        // HEAD requests must not open or read the file body.
        bool isHead = method.Equals("HEAD", StringComparison.OrdinalIgnoreCase);
        Stream? stream = (!isHead && len > 0)
            ? new BoundedFileStream(fullPath, start, len)
            : null;

        return new AssetRangeResponse(status, reason, headers, stream, len);
    }
}
