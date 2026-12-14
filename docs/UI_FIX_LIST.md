# MiLora — UI fix list (from testing on the phone, 13 Dec 2026)

Round 1 fixed on 13 Dec 2026 (owner asked). Items 1, 2, A, B, C, D done.

## Reported by the owner
1. Member app, Discover (top tabs: Discover / Shortlist / Requests / My profile): tabs are drawn as circles and the text spills outside the circle.
2. Member app, My profile (status card: Profile code, Display name, Location, Registered email, Last updated): values run past the right edge of the card (GR-311179, Akik, pdlsaktipur@gmail.com cut off). Labels wrap onto two lines ("Registered / email", "Last / updated").

## Noticed by Claude in the same screenshots (confirm with owner)
- A. Status bar (time, battery) sits on top of the magenta header; dark status-bar icons on magenta are hard to read.
- C. My profile: the page card is wider than the screen on the right side (card border runs off the edge), and the top of the card sits under the status bar.
- D. Profile code is "GR-311179". GR = groom (male), BR = bride (female). An earlier screenshot of this account's form showed Gender "Female (18+)". If the saved gender is female, the code prefix is wrong (possible bug: code made before gender was final). Verify in Supabase before fixing.
- B. Discover: the filter form fills the whole screen before any profile appears; filters could be folded into a "Filters" button.
