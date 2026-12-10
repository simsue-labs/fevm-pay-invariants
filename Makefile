.PHONY: setup test deep properties mutate clean

setup:
	./setup.sh

test: setup
	forge test

deep: setup
	FOUNDRY_PROFILE=deep forge test --match-contract PaymentsInvariantsTest

properties: setup
	forge test --match-contract PaymentsPropertiesTest

mutate: setup
	bash scripts/mutation_check.sh

clean:
	rm -rf out cache src lib .vendor
