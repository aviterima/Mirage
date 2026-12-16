
// Appended only to a disposable CI copy of the phone bridge's src/lib.rs.
// Neither side of this test has a network socket or a pairing record.
#[cfg(test)]
#[tokio::test]
async fn mac_opening_matches_phone() {
    use std::sync::atomic::AtomicBool;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let body = include_str!("../../../diagnostics/initial-reply/opening.json").trim_end();
    assert_eq!(body.len(), 177);
    let mut expected = b"RPPairing".to_vec();
    expected.extend_from_slice(&(body.len() as u16).to_be_bytes());
    expected.extend_from_slice(body.as_bytes());

    for (reply, code) in [(b"".as_slice(), 141), (b"R".as_slice(), 145)] {
        let (socket, mut peer) = tokio::io::duplex(1024);
        let started = AtomicBool::new(false);
        let phone = async { opening::start(socket, &started).await.err() };
        let capture = async {
            let mut request = vec![0u8; expected.len()];
            peer.read_exact(&mut request).await.unwrap();
            peer.write_all(reply).await.unwrap();
            peer.shutdown().await.unwrap();
            // Catch extra bytes or a second frame, even after a partial reply.
            peer.read_to_end(&mut request).await.unwrap();
            request
        };
        let (status, request) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::join!(phone, capture)
        })
        .await
        .expect("Opening did not finish within five seconds");
        assert_eq!(status, Some(code));
        // Keep unexpected request bytes out of CI logs.
        assert!(request == expected, "Mac and phone opening frames differ");
    }
}
