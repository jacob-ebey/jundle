export function Document({ children }: { children?: React.ReactNode }) {
  return (
    <html lang="en">
      <head>
        <meta charSet="utf8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0" />
        <link rel="preconnect" href="https://fonts.googleapis.com" />
        <link
          rel="preconnect"
          href="https://fonts.gstatic.com"
          crossOrigin=""
        />
        <link
          rel="stylesheet"
          href="https://fonts.googleapis.com/css2?family=Kode+Mono:wght@400..700&display=swap"
          precedence="font"
        />
        <link
          rel="preload"
          href="https://fonts.gstatic.com/s/kodemono/v5/A2B2n5pb0QgtVEPFnlYkkaoxzy4Dvdodq1Hx7jGxhAUmoH9iRx_MCXJK7BiVpYJK.woff2"
          as="font"
          crossOrigin=""
        />
      </head>
      <body className="font-['Kode_Mono']">{children}</body>
    </html>
  );
}
