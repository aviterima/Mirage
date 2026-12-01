//! Companion to the Mirage setup window. Only fixed status codes leave this process.
use idevice::{
    IdeviceService,
    afc::{AfcClient, opcode::AfcFopenMode},
    house_arrest::HouseArrestClient,
    installation_proxy::InstallationProxyClient,
    provider::IdeviceProvider,
    remote_pairing::{RemotePairingLockdownService, RpPairingFile},
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdDevice},
    utils::installation,
};
use std::{
    path::{Path, PathBuf},
    time::Duration,
};
use zeroize::Zeroizing;

const BUNDLE: &str = "com.mirage.iphone";
const PENDING_NAME: &str = "MirageSetup.pending";
const INBOX_NAME: &str = "MirageSetup.mobiledevicepairing";

#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(i32)]
enum Failure {
    Usb = 10,
    Multiple,
    Trust,
    Install,
    AppUnavailable,
    Pair,
    Verify,
    Transfer,
    Timeout,
    Request,
}

fn select_usb(devices: Vec<UsbmuxdDevice>) -> Result<UsbmuxdDevice, Failure> {
    let mut usb = devices
        .into_iter()
        .filter(|device| device.connection_type == Connection::Usb);
    let device = usb.next().ok_or(Failure::Usb)?;
    if usb.next().is_some() {
        return Err(Failure::Multiple);
    }
    Ok(device)
}

async fn install(provider: &dyn IdeviceProvider, ipa: &Path) -> Result<(), Failure> {
    let mut client = InstallationProxyClient::connect(provider)
        .await
        .map_err(|_| Failure::Trust)?;
    let apps = client
        .get_apps(Some("User"), Some(vec![BUNDLE.into()]))
        .await
        .map_err(|_| Failure::Install)?;
    if apps.contains_key(BUNDLE) {
        installation::upgrade_package(provider, ipa, None).await
    } else {
        installation::install_package(provider, ipa, None).await
    }
    .map_err(|_| Failure::Install)
}

async fn send(afc: &mut AfcClient, bytes: &[u8]) -> Result<(), Failure> {
    let temp = format!("/Documents/{PENDING_NAME}");
    let destination = format!("/Documents/{INBOX_NAME}");
    let result = async {
        let mut file = afc.open(&temp, AfcFopenMode::WrOnly).await?;
        let wrote = file.write_entire(bytes).await;
        file.close().await?;
        wrote?;
        if afc.get_file_info(&temp).await?.size != bytes.len() {
            return Err(Failure::Transfer);
        }
        afc.rename(&temp, destination).await?;
        Ok::<(), Failure>(())
    }
    .await;
    if result.is_err() {
        let _ = afc.remove(&temp).await;
    }
    result
}

impl From<idevice::IdeviceError> for Failure {
    fn from(_: idevice::IdeviceError) -> Self {
        Self::Transfer
    }
}

async fn prepare(ipa: Option<PathBuf>) -> Result<String, Failure> {
    // Use the local OS daemon, ignoring user-supplied network socket overrides.
    let address = UsbmuxdAddr::UnixSocket(UsbmuxdAddr::SOCKET_FILE.to_owned());
    let mut mux = address.connect(0).await.map_err(|_| Failure::Usb)?;
    let device = select_usb(mux.get_devices().await.map_err(|_| Failure::Usb)?)?;
    let provider = device.to_provider(address, "Mirage USB Setup");
    if let Some(ipa) = ipa {
        install(&provider, &ipa).await?;
    }
    let client = HouseArrestClient::connect(&provider)
        .await
        .map_err(|_| Failure::Trust)?;
    let mut afc = client
        .vend_documents(BUNDLE)
        .await
        .map_err(|_| Failure::AppUnavailable)?;
    let names = afc.list_dir("/Documents").await?;
    if names.iter().any(|name| name == PENDING_NAME) {
        afc.remove(format!("/Documents/{PENDING_NAME}")).await?;
    }
    if names.iter().any(|name| name == INBOX_NAME) {
        return Ok(device.udid);
    }

    // Give this attempt its own identity so a failed retry cannot revoke the phone's saved key.
    let identity = format!("Mirage-{}", uuid::Uuid::new_v4());
    let mut record = RpPairingFile::generate(&identity);
    let service = RemotePairingLockdownService::connect(&provider)
        .await
        .map_err(|_| Failure::Pair)?;
    let mut client = service.into_client(&identity).map_err(|_| Failure::Pair)?;
    // iPhone authorizes pairing via its own UI. End this attempt if a different device
    // requires interactive PIN entry. Never solicit a passcode in the Mac app.
    let requested_pin = tokio::sync::Notify::new();
    tokio::select! {
        result = client.connect(&mut record, || async {
            requested_pin.notify_one();
            std::future::pending::<String>().await
        }) => result.map_err(|_| Failure::Pair)?,
        _ = requested_pin.notified() => return Err(Failure::Trust),
    }
    drop(client);
    let service = RemotePairingLockdownService::connect(&provider)
        .await
        .map_err(|_| Failure::Verify)?;
    let mut verifier = service
        .into_client(&identity)
        .map_err(|_| Failure::Verify)?;
    verifier
        .attempt_pair_verify()
        .await
        .map_err(|_| Failure::Verify)?;
    verifier
        .validate_pairing(&mut record)
        .await
        .map_err(|_| Failure::Verify)?;
    let bytes = Zeroizing::new(record.to_bytes());
    send(&mut afc, &bytes).await?;
    Ok(device.udid)
}

fn prepare_image(udid: &str) -> i32 {
    use std::process::{Command, Stdio};
    let Ok(executable) = std::env::current_exe() else {
        return 22;
    };
    let Some(contents) = executable.parent().and_then(Path::parent) else {
        return 22;
    };
    let script = contents.join("Resources/prepare-developer-image.sh");
    match Command::new("/bin/bash")
        .arg(script)
        .arg(udid)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .ok()
        .and_then(|status| status.code())
    {
        Some(0) => 0,
        Some(20) => 20,
        Some(21) => 21,
        _ => 22,
    }
}

/// Called by the notarized executable and the Mac app that Xcode builds locally.
pub fn run(ipa: Option<PathBuf>) -> i32 {
    std::panic::set_hook(Box::new(|_| {}));
    std::panic::catch_unwind(|| run_usb(ipa)).unwrap_or(Failure::Request as i32)
}

#[tokio::main(flavor = "current_thread")]
async fn run_usb(ipa: Option<PathBuf>) -> i32 {
    let result = tokio::time::timeout(Duration::from_secs(240), prepare(ipa))
        .await
        .unwrap_or(Err(Failure::Timeout));
    match result {
        Ok(udid) => prepare_image(&udid),
        Err(error) => error as i32,
    }
}

// The Personal Team version installs through Xcode. USB setup only prepares the installed app.
#[unsafe(no_mangle)]
pub extern "C" fn mirage_prepare_personal_iphone() -> i32 {
    run(None)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn device(kind: Connection, id: u32) -> UsbmuxdDevice {
        UsbmuxdDevice {
            connection_type: kind,
            udid: String::new(),
            device_id: id,
        }
    }
    #[test]
    fn requires_one_wired_device_and_ignores_wireless_devices() {
        let network = Connection::Network("127.0.0.1".parse().unwrap());
        assert_eq!(
            select_usb(vec![device(network.clone(), 1)]).unwrap_err(),
            Failure::Usb
        );
        assert_eq!(
            select_usb(vec![device(network, 1), device(Connection::Usb, 2)])
                .unwrap()
                .device_id,
            2
        );
        assert_eq!(
            select_usb(vec![device(Connection::Usb, 1), device(Connection::Usb, 2)]).unwrap_err(),
            Failure::Multiple
        );
    }
}
