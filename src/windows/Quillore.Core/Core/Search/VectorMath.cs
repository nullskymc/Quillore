using System.Numerics;

namespace Quillore.Windows.Core.Search;

/// <summary>
/// SIMD-accelerated vector math helpers using <see cref="Vector{T}"/> (AVX2/AVX-512 on x64, AdvSIMD on ARM64).
/// </summary>
public static class VectorMath
{
    public static float L2Norm(ReadOnlySpan<float> v)
    {
        var sumSq = DotProductSimd(v, v);
        return sumSq > 0f ? MathF.Sqrt(sumSq) : 0f;
    }

    public static float[] L2Normalize(float[] v)
    {
        if (v.Length == 0) return v;
        var norm = L2Norm(v);
        if (norm <= 1e-12f) return v;
        var inv = 1f / norm;
        var width = Vector<float>.Count;
        var invVec = new Vector<float>(inv);
        int i = 0;
        if (Vector.IsHardwareAccelerated && v.Length >= width)
        {
            for (; i <= v.Length - width; i += width)
            {
                var vec = new Vector<float>(v, i) * invVec;
                vec.CopyTo(v, i);
            }
        }
        for (; i < v.Length; i++)
        {
            v[i] *= inv;
        }
        return v;
    }

    public static float DotProductSimd(ReadOnlySpan<float> a, ReadOnlySpan<float> b)
    {
        int len = Math.Min(a.Length, b.Length);
        if (len == 0) return 0f;

        int i = 0;
        float sum = 0f;
        int width = Vector<float>.Count;

        if (Vector.IsHardwareAccelerated && len >= width)
        {
            var acc = Vector<float>.Zero;
            int limit = len - width;
            for (; i <= limit; i += width)
            {
                var va = new Vector<float>(a.Slice(i, width));
                var vb = new Vector<float>(b.Slice(i, width));
                acc += va * vb;
            }
            sum = Vector.Dot(acc, Vector<float>.One);
        }

        for (; i < len; i++)
        {
            sum += a[i] * b[i];
        }
        return sum;
    }
}
