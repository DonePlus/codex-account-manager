using System;
using System.IO;
using System.Text;
using System.Security;
using System.Runtime.InteropServices;
using Windows.Security.Cryptography;
using Windows.Security.Cryptography.Core;
using Windows.Storage.Streams;

// CXP2: 4-byte version, 16-byte salt, 12-byte nonce, 16-byte GCM tag, ciphertext.
// The whole header is authenticated. Passwords never enter process arguments or files.
public static class TransferPack {
    private static IBuffer BufferOf(byte[] data, int offset, int count) {
        byte[] copy = new byte[count];
        Array.Copy(data, offset, copy, 0, count);
        return CryptographicBuffer.CreateFromByteArray(copy);
    }
    private static void Copy(IBuffer src, byte[] dest, int offset) {
        byte[] bytes;
        CryptographicBuffer.CopyToByteArray(src, out bytes);
        Array.Copy(bytes, 0, dest, offset, bytes.Length);
    }
    private static CryptographicKey Key(SecureString password, IBuffer salt) {
        if (password == null || password.Length == 0) throw new ArgumentException("Password required");
        IntPtr ptr = Marshal.SecureStringToGlobalAllocUnicode(password);
        char[] chars = new char[password.Length];
        byte[] bytes = null;
        try {
            Marshal.Copy(ptr, chars, 0, chars.Length);
            bytes = Encoding.UTF8.GetBytes(chars);
            var pbkdf = KeyDerivationAlgorithmProvider.OpenAlgorithm(KeyDerivationAlgorithmNames.Pbkdf2Sha256);
            var secret = pbkdf.CreateKey(CryptographicBuffer.CreateFromByteArray(bytes));
            var param = KeyDerivationParameters.BuildForPbkdf2(salt, 1500000);
            var derived = CryptographicEngine.DeriveKeyMaterial(secret, param, 32);
            return SymmetricKeyAlgorithmProvider.OpenAlgorithm(SymmetricAlgorithmNames.AesGcm).CreateSymmetricKey(derived);
        } finally {
            Marshal.ZeroFreeGlobalAllocUnicode(ptr);
            Array.Clear(chars, 0, chars.Length);
            if (bytes != null) Array.Clear(bytes, 0, bytes.Length);
        }
    }
    public static byte[] Seal(byte[] data, SecureString password) {
        byte[] result = new byte[data.Length+48];
        Array.Copy(Encoding.ASCII.GetBytes("CXP2"), result, 4);
        var salt = CryptographicBuffer.GenerateRandom(16);
        var nonce = CryptographicBuffer.GenerateRandom(12);
        Copy(salt, result, 4);
        Copy(nonce, result, 20);
        var output = CryptographicEngine.EncryptAndAuthenticate(Key(password, salt),
            CryptographicBuffer.CreateFromByteArray(data), nonce, BufferOf(result,0,32));
        Copy(output.AuthenticationTag, result, 32);
        Copy(output.EncryptedData, result, 48);
        return result;
    }
    public static byte[] Open(byte[] data, SecureString password) {
        if (data.Length <= 48 || Encoding.ASCII.GetString(data,0,4) != "CXP2")
            throw new InvalidDataException();
        var key = Key(password, BufferOf(data,4,16));
        var plain = CryptographicEngine.DecryptAndAuthenticate(key,
            BufferOf(data,48,data.Length-48), BufferOf(data,20,12), BufferOf(data,32,16), BufferOf(data,0,32));
        byte[] bytes;
        CryptographicBuffer.CopyToByteArray(plain, out bytes);
        return bytes;
    }
}