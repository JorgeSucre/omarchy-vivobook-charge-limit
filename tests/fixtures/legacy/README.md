Backend files exactly as releases before 1.1.0 installed them, taken from git
(`v1.0.0` = da47051; `assem` = the assem.charge-limit plugin's backend, ce9f6c0
and its unchanged polkit rule from 73c3d1c). tests/run.sh lays them out in a
fake root to test migration. They are data: nothing here is installed.
