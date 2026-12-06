# actest2: offline Autocorrect v2 harness

Runs the app's own Shared/Autocorrect.swift + Shared/AutocorrectV2.swift on the autocorrect lab's 218 labelled
messages (leave-one-out: personal table + corpus lexicon rebuilt without the held-out message) and writes outputs
that ~/autocorrect_lab/score_swift.py scores with the lab's eval.py (and diffs against the Python run).

    cd ~/AgentsApp/tools/actest2
    DEVELOPER_DIR=~/Downloads/Xcode.app/Contents/Developer xcrun swiftc -O ../../Shared/Autocorrect.swift ../../Shared/AutocorrectV2.swift main.swift -o actest2
    ./actest2 ~/autocorrect_lab out.json            # fair (LOO); add --insample for in-sample
    python3 ~/autocorrect_lab/score_swift.py out.json ~/autocorrect_lab/out_c5mac.json
    ./actest2 ~/autocorrect_lab - --export ../../Resources/autocorrect_personal.json   # rebuild the shipped table

Expected (2026-10-23, c5): voice 19/29, typing 125/191, wrong changes 2; outputs identical to Python 218/218.
