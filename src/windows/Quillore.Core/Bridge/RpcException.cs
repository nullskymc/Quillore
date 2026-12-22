namespace Quillore.Windows.Bridge;

/// <summary>
/// Structured error thrown by RPC handlers so callers receive a well-formed
/// JSON-RPC error payload with a category rather than an unhandled runtime exception.
/// </summary>
public sealed class RpcException : Exception
{
    public string Category { get; }

    public RpcException(string message, string category = "invalidFormat", Exception? innerException = null)
        : base(message, innerException)
    {
        Category = string.IsNullOrWhiteSpace(category) ? "unexpected" : category;
    }
}
