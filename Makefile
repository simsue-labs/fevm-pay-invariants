.PHONY: setup test deep properties campaign docs mutate clean echidna medusa

setup:
	./setup.sh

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

echidna: setup
	bash scripts/engines.sh echidna

medusa: setup
	bash scripts/engines.sh medusa

clean:
	rm -rf out cache src lib .vendor .tools echidna-corpus medusa-corpus
