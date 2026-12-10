# 📶 Cheeky — Wi-Fi Command Center

> *"Who finished the bundle?!"* 🕵️ This app tells you the truth.

A Python app that watches your whole home Wi-Fi live: how fast it is, who's using it, and how close the house is to the Fair Usage Policy (FUP) limit. Built because Safaricom's FUP kept sneaking up on me 😤

![FUP page](images/fup.png)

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

### 🧭 More
- 7 pages: Overview, FUP, Devices, Internet, Data usage, Apps, Laptop
- Router connection status, ping and signal in the top bar
- Quick search with **Ctrl + K** ⌨️

---

## 📸 Screenshots

| FUP | Devices |
|---|---|
| ![FUP page](images/fup.png) | ![Devices page](images/devices.png) |

*(Private info like IP and MAC addresses is blurred.)*

---

## 🧠 How It Works

```
Router  +  this laptop's network card
        │
        ▼
  Collector  ──►  reads traffic and connected devices
        │
        ▼
  SQLite database  ──►  stores usage history for the FUP cycle
        │
        ▼
  Dashboard  ──►  FUP gauge, live charts, device radar
```

---

## 🛠️ Tech Stack

![Python](https://img.shields.io/badge/Python-3776AB?style=for-the-badge&logo=python&logoColor=white)
![SQLite](https://img.shields.io/badge/SQLite-003B57?style=for-the-badge&logo=sqlite&logoColor=white)

- **Python**: the whole backend
- **psutil**: reads this laptop's network stats
- **SQLite**: stores usage history in one small file

---

## 🚀 How to Run It

**1. Clone the repo**
```bash
git clone https://github.com/snappy-ken/REPO_NAME.git
cd REPO_NAME
```

**2. Install the libraries**
```bash
pip install psutil streamlit
```

**3. Start the collector** (leave this running)
```bash
python check.py
```

**4. Open a second terminal and start the dashboard**
```bash
streamlit run dashboard.py
```

> ⚠️ **Tip:** never name any of your files `psutil.py`. Python will import your file instead of the real library and everything breaks 💀

---

## 🗺️ Roadmap

- [x] Track laptop usage
- [x] Read whole-house traffic from the router
- [x] FUP gauge with forecast and reset countdown
- [x] Device radar with block / schedule / rename
- [ ] Alerts when the house gets close to the FUP limit 🚨
- [ ] Ask a local AI (Ollama): *"Why was my Wi-Fi slow today?"* 🤖

---

## 👤 Author

**Kenneth Nganga Mburu** · [@snappy-ken](https://github.com/snappy-ken)

CS student building AI tools and useful apps 🚀

⭐ If this saved your bundle, drop a star!
