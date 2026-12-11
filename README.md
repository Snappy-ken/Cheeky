# 📶 Cheeky — Wi-Fi Command Center

> *"Who finished the bundle?!"* 🕵️ This app tells you the truth.

A Windows app that watches your whole home Wi-Fi live: how fast it is, who's using it, and how close the house is to the Fair Usage Policy (FUP) limit. Built because Safaricom's FUP kept sneaking up on me 😤

![FUP page](fup.png)

---

## ✨ Features

### 🚦 FUP Tracker
- Big gauge showing **how much of the FUP the whole house has used** this cycle
- **Forecast:** "on pace for X GB" so you know if you'll make it to the reset date
- **Safe per day** vs **average per day**, so you know how much you can still use daily
- Countdown to the **reset date**
- **Who used it:** splits usage between *this laptop* and *everyone else*
- Counts **download + upload together**, just like Safaricom does

### ⚡ Live Traffic
- Live **download and upload speed** for the whole house, read straight from the router
- Split into **this laptop** vs **everyone else** (phones, TVs, other computers)
- Live charts of the **last 5 minutes**

### 📡 Devices
- **Network radar:** every online device shows up as a blip, grouped by Wired / 2.4 GHz / 5 GHz
- **Roster:** online, blocked, new today and scheduled devices at a glance
- Full device list with **band** and **how long each device has been online**
- **Rename**, **schedule**, **block** or **forget** any device 🚫

### 📱 Phone App
- An **Android app** so you can check the dashboard from your phone on the home Wi-Fi
- Only **paired phones** can get in 🔒
- Only pair once and continue enjoying

### 🧭 More
- 7 pages: Overview, FUP, Devices, Internet, Data usage, Apps, Laptop
- Router connection status, ping and signal in the top bar
- Runs quietly in the background with a **tray icon**
- Quick search with **Ctrl + K** ⌨️

---

## 📸 Screenshots

| FUP | Devices |
|---|---|
| ![FUP page](fup.png) | ![Devices page](devices.png) |

*(Private info like IP and MAC addresses is blurred.)*

---

## 🧠 How It Works

```
Router (Huawei HG8145V6)  +  this laptop
        │
        ▼
  Background workers  ──►  collector.ps1, worker.ps1, apps.ps1
        │                  read traffic, devices and app usage
        ▼
  server.ps1  ──►  small local web server (port 8765)
        │
        ▼
  index.html  ──►  the dashboard: FUP gauge, live charts, device radar
```

- The workers do the slow stuff (asking the router, reading network stats), so the page **never freezes** waiting for them ⚡
- Everything the app records stays **on your laptop** in a `data/` folder

---

## 🛠️ Tech Stack

![PowerShell](https://img.shields.io/badge/PowerShell-5391FE?style=for-the-badge&logo=powershell&logoColor=white)
![HTML5](https://img.shields.io/badge/HTML5-E34F26?style=for-the-badge&logo=html5&logoColor=white)
![JavaScript](https://img.shields.io/badge/JavaScript-F7DF1E?style=for-the-badge&logo=javascript&logoColor=black)
![Kotlin](https://img.shields.io/badge/Kotlin-7F52FF?style=for-the-badge&logo=kotlin&logoColor=white)

- **PowerShell**: the backend, the background workers and the local web server
- **HTML + JavaScript**: the dashboard itself
- **Kotlin**: the Android phone app
- **Pester**: tests for the PowerShell code

---

## 🚀 How to Run It

> Works on **Windows** with a **Huawei HG8145V6** router (Safaricom fibre).

**1. Clone the repo**
```bash
git clone https://github.com/Snappy-ken/WifiDashboard.git
```

**2. Start it**

Double-click **`Start Wi-Fi Dashboard.bat`** 🖱️ The dashboard opens at `http://localhost:8765` and a tray icon appears.

**3. Connect your router**

Click **Router login** in the dashboard and enter your router's admin username and password.

> 🔒 Your router login is saved only on your laptop in `router.json`, which is in `.gitignore`, so it is **never uploaded to GitHub**.

**4. (Optional) Open it on your phone**

Run this once as administrator so phones on your home Wi-Fi can connect:
```powershell
powershell -ExecutionPolicy Bypass -File setup-phone-access.ps1 -Networks "YOUR_WIFI_NAME"
```

**To stop it:** double-click **`Stop Wi-Fi Dashboard.bat`**

---

## 🗺️ Roadmap

- [x] Track laptop usage
- [x] Read whole-house traffic from the router
- [x] FUP gauge with forecast and reset countdown
- [x] Device radar with block / schedule / rename
- [x] Android phone app
- [ ] Alerts when the house gets close to the FUP limit 🚨
- [ ] Ask a local AI (Ollama): *"Why was my Wi-Fi slow today?"* 🤖

---

## 👤 Author

**Kenneth Nganga Mburu** · [@snappy-ken](https://github.com/snappy-ken)

CS student building AI tools and useful apps 🚀

⭐ If this saved your bundle, drop a star!
