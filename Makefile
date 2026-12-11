.PHONY: setup test deep properties campaign docs mutate clean fork echidna medusa

setup:
	bash setup.sh   # the file arrives without its exec bit; bash does not need one

test: setup
	forge test

deep: setup
	FOUNDRY_PROFILE=deep forge test --match-contract PaymentsInvariantsTest

docs:
	python3 scripts/check_docs.py --selftest && python3 scripts/check_docs.py

campaign: setup
	python3 scripts/campaign.py

properties: setup
	forge test --match-contract PaymentsPropertiesTest

mutate: setup
	bash scripts/mutation_check.sh

fork: setup
	CALIBNET_RPC_URL=$${CALIBNET_RPC_URL:-https://api.calibration.node.glif.io/rpc/v1} \
		forge test --match-path 'test/fork/*'

echidna: setup
	bash scripts/engines.sh echidna

medusa: setup
	bash scripts/engines.sh medusa

clean:
	rm -rf out cache src lib .vendor .tools echidna-corpus medusa-corpus
