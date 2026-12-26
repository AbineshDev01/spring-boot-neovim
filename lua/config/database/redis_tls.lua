-- Source of the TLS pipe of redis_client.lua: Neovim has no TLS of its own, but
-- every Spring project has a JDK, whose trust store the application uses too.
return [=[
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import javax.net.ssl.SSLParameters;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.SSLSocketFactory;

public final class NvimTlsPipe {
    public static void main(String[] args) throws Exception {
        try {
            Socket plain = new Socket();
            plain.connect(new InetSocketAddress(args[0], Integer.parseInt(args[1])), 10000);
            SSLSocket socket = (SSLSocket) ((SSLSocketFactory) SSLSocketFactory.getDefault())
                .createSocket(plain, args[0], Integer.parseInt(args[1]), true);
            SSLParameters parameters = socket.getSSLParameters();
            parameters.setEndpointIdentificationAlgorithm("HTTPS"); // else any valid certificate will do
            socket.setSSLParameters(parameters);
            socket.setTcpNoDelay(true);
            socket.startHandshake();
            Thread sender = new Thread(() -> {
                try {
                    copy(System.in, socket.getOutputStream());
                } catch (IOException e) {
                    // the other direction ends as well, and says why
                }
                System.exit(0);
            });
            sender.setDaemon(true);
            sender.start();
            copy(socket.getInputStream(), System.out);
        } catch (IOException e) {
            System.err.println("TLS: " + e.getMessage());
            System.exit(1);
        }
        System.exit(0);
    }

    private static void copy(InputStream from, OutputStream to) throws IOException {
        byte[] buffer = new byte[65536];
        int count;
        while ((count = from.read(buffer)) != -1) {
            to.write(buffer, 0, count);
            to.flush();
        }
    }
}
]=]
